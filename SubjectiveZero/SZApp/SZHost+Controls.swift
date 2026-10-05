// SPDX-License-Identifier: AGPL-3.0-only
// Controls panels: one tile per node whose `Card.swift` is open. `controlsPanels` says which node
// each `.controls` tile belongs to; the tile itself lives in the panel layout (or its own window)
// like any other, so moving, popping out and docking need nothing from here. Opening allocates the
// lowest free tile; closing the tile, deleting the node or switching project forgets it.
import AppKit
import Foundation
import SZCore

extension SZHost {
    /// The open Controls panel showing `node`, if any.
    func controlsPanel(for node: SZNodeID) -> SZPanelID? {
        controlsPanels.first { $0.value == node }?.key
    }

    /// Open `node`'s controls in their own panel (already open: bring its window forward). The
    /// first lands at the kind's remembered spot, later ones under the newest Controls tile.
    @discardableResult
    func openControls(node: SZNodeID) -> Bool {
        guard store.project?.graph.node(id: node) != nil, nodeHasCardSource(node) else {
            status = "\(mutationTitle(node)) has no controls"
            return false
        }
        if let open = controlsPanel(for: node) {
            if isPoppedOut(open) { popoutManager.bringToFront(open) }
            return true
        }
        let taken = Set(controlsPanels.keys).union(panelLayout.presentIDs).union(poppedOutPanels.keys)
        guard let free = (0..<SZPanelKind.controls.maxInstances)
            .map({ SZPanelID(.controls, instance: $0) }).first(where: { !taken.contains($0) }) else {
            status = "Close a Controls panel first: \(SZPanelKind.controls.maxInstances) are open"
            return false
        }
        controlsPanels[free] = node
        maximizedPanel = nil   // any structural edit exits maximize
        if let newest = panelLayout.root.leafIDs.last(where: { $0.kind == .controls }) {
            panelLayout.insertPanel(free, onto: newest, zone: .bottom)
        } else {
            panelLayout.insertPanel(free)
        }
        panelLayout.normalize()
        persistAppState()
        refreshPreviewStream()   // mounts the controls and watches their backdrop
        return true
    }

    func closeControls(node: SZNodeID) {
        if let id = controlsPanel(for: node) { closePanel(id) }
    }

    /// A closed tile stops being anyone's: the next node to open controls reuses it.
    func forgetControlsPanel(_ id: SZPanelID) {
        guard controlsPanels.removeValue(forKey: id) != nil else { return }
        refreshPreviewStream()
    }

    /// Keep tiles and owners in step with the graph: close a panel whose node left the project,
    /// drop a `.controls` tile nobody owns (a layout saved under another project). Runs on the
    /// graph hook; skipped until a project is loaded so a relaunch keeps its panels.
    func syncControlsPanels() {
        guard let graph = store.project?.graph else { return }
        for (id, node) in controlsPanels where graph.node(id: node) == nil {
            closeControlsTile(id)
        }
        let live = panelLayout.root.leafIDs + poppedOutPanels.keys
        for id in live where id.kind == .controls && controlsPanels[id] == nil {
            closeControlsTile(id)
        }
        for id in controlsPanels.keys where !live.contains(id) { controlsPanels[id] = nil }
        popoutManager.refreshTitles { panelTitle($0) }   // a renamed node renames its window
    }

    private func closeControlsTile(_ id: SZPanelID) {
        controlsPanels[id] = nil
        if isPoppedOut(id) {
            poppedOutPanels[id] = nil
            popoutManager.closePopout(id: id, reason: .panelClosed)
        } else if panelLayout.contains(id) {
            if maximizedPanel == id { maximizedPanel = nil }
            panelLayout.removePanel(id)
            panelLayout.normalize()
        }
        persistAppState()
    }

    /// "Controls · Corner Pin". Two nodes sharing a title are told apart by a number, in the order
    /// they were added: "Controls · Corner Pin 2".
    func controlsPanelTitle(_ id: SZPanelID) -> String {
        guard let node = controlsPanels[id], let graph = store.project?.graph,
              let title = graph.node(id: node)?.title else { return SZPanelKind.controls.displayName }
        let twins = graph.nodes.filter { $0.title == title }
        guard twins.count > 1, let rank = twins.firstIndex(where: { $0.id == node }) else {
            return "Controls · \(title)"
        }
        return "Controls · \(title) \(rank + 1)"
    }
}
