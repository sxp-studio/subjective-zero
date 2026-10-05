// SPDX-License-Identifier: AGPL-3.0-only
// Live node previews — the host half. Owns the Graph ▸ Live Previews pref, the
// per-node preview toggle op (the card's photo icon + `ui_set_node_body`), and the watch set the
// renderer's preview stream captures: effective-preview nodes ∩ the editor's visible set, capped.
// Event-driven end to end — graph edits arrive via Observation on the store, camera moves via the
// panel's visible-set callback, frames via the backend's publish callback. Either renderer publishes
// IOSurfaces (the Metal runtime zero-copy, the web page through an atlas readback, SZWebPreviewSink)
// that go straight into the cards' frame boxes (and from there to CALayer.contents). With no
// viewport showing, a native watch set is what keeps the Metal loop paced
// (SZHost+Viewports.applyRenderDrive).
import Foundation
import SZCore
import SZRuntime
import SZUI

extension SZHost {
    /// Thumb budget — bounds capture bandwidth; applies to visible nodes once the editor reports.
    nonisolated static let previewMaxThumbs = 24
    /// Long-edge pixels of a thumb target — 2x a ~160pt preview region, crisp on Retina.
    nonisolated static let previewMaxDimension = 320
    /// The same while a Controls panel shows a backdrop: the picture fills a panel, not a card.
    /// The stream has one size for every target, so the card thumbs grow with it.
    nonisolated static let controlsBackdropDimension = 1280

    /// Graph ▸ Live Previews — the gate over per-card preview bodies. One write: the panel threads
    /// this value into every layout call and the cards compare it, so a flip reflows each card once.
    func setLivePreviews(_ on: Bool) {
        livePreviews = on
        if !on { previewFrames.clear() }
        refreshPreviewStream()
        persistAppState()
    }

    /// The apply path for a card body — shared by the photo toggle and `ui_set_node_body`, so both
    /// ride one choreography: store write → drop the node's stale thumb (a retargeted preview must
    /// never keep showing the old port's frame) → persist → watch-set refresh.
    @discardableResult
    func setNodeBody(node id: SZNodeID, body: SZNodeBody?, origin: SZMutationOrigin = .user) -> Bool {
        if let denial = fenceDenial(nodes: [id], origin: origin) {
            status = denial
            return false
        }
        let previous = store.project?.graph.node(id: id)?.body
        guard store.setNodeBody(id: id, body: body) else { return false }
        // What the card shows is a decision; a fold is not.
        if body?.mode != previous?.mode || body?.previewPort != previous?.previewPort {
            noteMutation("set card body", ["\(mutationTitle(id)): \(body?.mode.rawValue ?? "auto")"], origin: origin)
        }
        previewFrames.frame(for: id).surface = nil
        persistProject()
        refreshPreviewStream()
        return true
    }

    /// Toggle a texture output as the card's live preview — the node card's photo icon. Clicking the
    /// port the card effectively previews (including via the nil-body auto-preview fallback) turns
    /// the preview off (explicit `.none`); clicking any other texture output points the preview at
    /// it. Graph state, persisted with the project like `position`. Returns the applied body.
    /// Resolves through `applyNodeBody` — the one body-edit path.
    @discardableResult
    func toggleNodePreview(node id: SZNodeID, port: String) -> SZNodeBody? {
        guard let node = store.project?.graph.node(id: id) else { return nil }
        return try? applyNodeBody(node: id, mode: node.effectivePreviewPort == port ? .none : .preview, port: port)
    }

    /// Fold or unfold a card's port rows — the chevron pill and the context menu's Hide/Show Plugs.
    /// The card keeps its top edge: the collapse always removes a whole number of grid cells, so
    /// moving the centre by half of that leaves all four edges on grid for any row count. The move
    /// lands before the body write, so the pair persists once.
    @discardableResult
    func toggleNodePlugs(node id: SZNodeID) -> SZNodeBody? {
        guard let node = store.project?.graph.node(id: id),
              SZNodeLayout.canFoldPlugs(node, previewsEnabled: livePreviews) else { return nil }
        let folding = SZNodeLayout.showsPlugs(of: node, previewsEnabled: livePreviews)
        let shift = SZNodeLayout.foldDelta(of: node, previewsEnabled: livePreviews) / 2
        if shift != 0 {
            // Folding shrinks the card, so the centre rises by half the loss to leave the top edge put.
            _ = store.moveNode(id: id, to: SZPoint(x: node.position.x,
                                                   y: node.position.y + (folding ? -shift : shift)))
        }
        return try? applyNodeBody(node: id, mode: node.effectiveBodyMode, port: node.effectivePreviewPort,
                                  plugs: !folding)
    }

    // MARK: - Watch-set maintenance (event-driven)

    /// The editor's visible-node report (SZNodeEditorPanel → SZApp closure). `nil` until the first
    /// report — no culling then, so headless/MCP sessions (no editor panel mounted) still stream.
    func setVisiblePreviewNodes(_ nodes: Set<SZNodeID>) {
        visiblePreviewNodes = nodes
        refreshPreviewStream()
    }

    /// Project-switch teardown — the one unwatch home (clearPerProjectState calls it): cancel any
    /// pending refresh, forget the old project's visible-set report (the panel re-reports for the
    /// new graph), and unwatch everything. A late in-flight publish is dropped by
    /// `applyPreviewFrames`' re-validation; this just stops encoding for a dead graph.
    func resetPreviewStreamForProjectSwitch() {
        previewWatchDebounce?.cancel()
        previewWatchDebounce = nil
        visiblePreviewNodes = nil
        lastPushedWatchKeys = []
        backend?.setWatchedPreviews([], maxDimension: Self.previewMaxDimension)
        applyRenderDrive()
    }

    /// The texture output streamed for `node` right now: its controls' backdrop while their panel
    /// is open, else what its card previews. One stream per node, so the backdrop wins.
    func previewStreamPort(for node: SZNode) -> String? {
        if controlsPanel(for: node.id) != nil, let backdrop = node.controlsBackdropPort { return backdrop }
        return livePreviews ? node.effectivePreviewPort : nil
    }

    /// Recompute the watched set now and push it to the renderer iff it changed. Cheap (one graph
    /// scan + ordered-key compare), so every mutation chokepoint just calls it. The watch set is also
    /// the thumbs' demand on the render loop (each push re-applies the render drive). Card thumbs
    /// follow the editor's visible set and drop out when the main window can't show pixels; an open
    /// Controls panel's backdrop is watched regardless.
    func refreshPreviewStream() {
        syncControlsPanels()
        cardHost.graphDidChange()
        guard let backend else { return }
        var wanted: [(node: SZNodeID, port: String)] = []
        var dimension = Self.previewMaxDimension
        if capabilities.streamsPreviews, let graph = store.project?.graph {
            previewFrames.prune(keeping: Set(graph.nodes.map(\.id)))
            let controls = Set(controlsPanels.values)
            for node in graph.nodes where controls.contains(node.id) {
                guard let port = node.controlsBackdropPort else { continue }
                wanted.append((node.id, port))
                dimension = Self.controlsBackdropDimension
            }
            if livePreviews, popoutManager.mainWindowIsDisplayable {
                for node in graph.nodes where !controls.contains(node.id) || node.controlsBackdropPort == nil {
                    guard wanted.count < Self.previewMaxThumbs else { break }
                    guard let port = node.effectivePreviewPort else { continue }
                    if let visible = visiblePreviewNodes, !visible.contains(node.id) { continue }
                    wanted.append((node.id, port))
                }
            }
        }
        let keys = wanted.map { "\($0.node.uuidString):\($0.port)" } + (wanted.isEmpty ? [] : ["@\(dimension)"])
        guard keys != lastPushedWatchKeys else { return }
        lastPushedWatchKeys = keys
        backend.setWatchedPreviews(wanted, maxDimension: dimension)
        applyRenderDrive()
    }

    /// Observe the store for graph edits (every `mutate` reassigns `project`, so this fires on any
    /// edit — including drags, which the 100ms debounce + set-compare absorb) and re-arm. The one
    /// event source `refreshPreviewStream`'s explicit call sites can't cover: agent-driven edits
    /// that add/remove/retarget texture nodes mid-run.
    func armPreviewGraphObservation() {
        withObservationTracking {
            _ = store.project?.graph
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.schedulePreviewWatchRefresh()
                self.armPreviewGraphObservation()
            }
        }
    }

    private func schedulePreviewWatchRefresh() {
        previewWatchDebounce?.cancel()
        previewWatchDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.refreshPreviewStream()
        }
    }

    // MARK: - Frame delivery

    /// Install a renderer's publish path (the Metal runtime from `start()`, a page when it mounts). Fires
    /// off the main actor: hop, and apply only for the backend that renders now, since the Metal runtime
    /// stays alive under a web project.
    func installPreviewFrameSink(_ backend: any SZRenderBackend) {
        let identity = ObjectIdentifier(backend)
        backend.setPreviewFrameCallback { [weak self] frames in
            Task { @MainActor [weak self] in
                guard let self, let live = self.backend, ObjectIdentifier(live) == identity else { return }
                self.applyPreviewFrames(frames)
            }
        }
    }

    /// Write published surfaces into the cards' frame boxes — re-validating each against the live
    /// graph first: a publish races project switches, deletes, and retargets (the pass was encoded
    /// against an older world), and a stale write would resurrect pruned boxes.
    private func applyPreviewFrames(_ frames: [SZNodePreviewSurface]) {
        guard capabilities.streamsPreviews, let graph = store.project?.graph else { return }
        for frame in frames {
            guard let node = graph.node(id: frame.node),
                  previewStreamPort(for: node) == frame.port else { continue }
            previewFrames.frame(for: frame.node).surface = frame.surface
        }
    }
}
