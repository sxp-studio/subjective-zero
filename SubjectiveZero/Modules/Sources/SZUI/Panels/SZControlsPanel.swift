// SPDX-License-Identifier: AGPL-3.0-only
// One node's controls: the SwiftUI view its `Card.swift` compiles to, filling a panel tile. Under
// it, when the contract asks (`card.backdrop`), the node's live output; on top a spinner while the
// dylib compiles, a warning chip when the latest edit failed but the previous build still runs,
// and the error chip when it never mounted.
//
// The content arrives as the dylib's root view value (AnyView), so it joins this hierarchy as
// first-class SwiftUI. The mount is an observable per-node box (the `SZNodePreviewFrame` pattern):
// the host writes it, this view reads it. The panel reports its size to the host, which hands it
// to the controls as `state.bodySize` and places the backdrop inside it.
import SwiftUI
import SZCore

/// The lifecycle of one node's mounted controls. `ready.warning` is the keep-last-good rule made
/// visible: a red hot reload keeps the previous build mounted and rides its first error line here;
/// `failed` is only for controls that never mounted (first compile red, or no Card.swift on disk).
public enum SZCardMountState: Equatable, Sendable {
    case loading
    case ready(warning: String?)
    case failed(message: String)
}

/// One node's mount, as the host writes it and the panel reads it. Stable per node.
@Observable
@MainActor
public final class SZCardMount {
    public var state: SZCardMountState = .loading
    /// The dylib's root view value while `.ready`.
    public var content: AnyView?
    /// Where the live output sits under the controls, in panel points (nil = no backdrop).
    public var backdrop: CGRect?
    public init() {}
}

/// The UI's window into the app's card host — a stable object ref (the `SZNodePreviewFrames`
/// pattern), excluded from every view `==`.
@MainActor
public protocol SZControlsProvider: AnyObject {
    /// The node's mount box, nil when its controls are not open.
    func mount(for node: SZNodeID) -> SZCardMount?
    /// Whether `node`'s folder holds a `Card.swift`, i.e. whether it has controls to open.
    func hasCardSource(for node: SZNodeID) -> Bool
    /// Whether a Controls panel for `node` is open (a tile or its own window).
    func controlsOpen(for node: SZNodeID) -> Bool
    /// Open or close the node's Controls panel.
    func setControlsOpen(node: SZNodeID, _ open: Bool)
    /// The size the node's Controls panel gives its content.
    func setControlsSize(node: SZNodeID, _ size: CGSize)
    /// Open the node's `Card.swift` in the user's editor (saving hot-reloads the controls).
    func openCardSource(node: SZNodeID)
    /// Scaffold a starter `Card.swift` into the node's folder, open its panel, and open the file.
    func createCard(node: SZNodeID)
}

public struct SZControlsPanel: View {
    let nodeID: SZNodeID
    var mount: SZCardMount?
    var backdropFrame: SZNodePreviewFrame?
    var provider: (any SZControlsProvider)?

    public init(nodeID: SZNodeID, mount: SZCardMount?, backdropFrame: SZNodePreviewFrame?,
                provider: (any SZControlsProvider)?) {
        self.nodeID = nodeID
        self.mount = mount
        self.backdropFrame = backdropFrame
        self.provider = provider
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if let rect = mount?.backdrop {
                    // Square: overlay handles sit on the image corners.
                    SZNodePreviewThumb(frame: backdropFrame, cornerRadius: 0)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                }
                switch mount?.state {
                case .ready(let warning):
                    if let content = mount?.content {
                        content
                    } else {
                        spinner
                    }
                    if let warning { warningChip(warning) }
                case .failed(let message):
                    errorChip(message)
                case .loading, .none:
                    spinner
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            // The controls' own space: their gestures resolve against it.
            .coordinateSpace(name: "sz-card-body")
            .clipped()
            .onChange(of: geo.size, initial: true) { _, size in
                provider?.setControlsSize(node: nodeID, size)
            }
        }
    }

    private var spinner: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The keep-last-good badge: the mounted build is stale because the latest edit didn't compile.
    private func warningChip(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .semibold))
            Text(message)
                .font(.system(size: 10))
                .lineLimit(1)
        }
        .foregroundStyle(.black.opacity(0.85))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.yellow.opacity(0.9), in: Capsule())
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .allowsHitTesting(false)
        .help(message)
    }

    private func errorChip(_ message: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.yellow.opacity(0.9))
                Text("Controls failed to load")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Text(message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
                .lineLimit(4)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Button("Open Card.swift") {
                provider?.openCardSource(node: nodeID)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
