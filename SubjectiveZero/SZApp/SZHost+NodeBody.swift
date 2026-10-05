// SPDX-License-Identifier: AGPL-3.0-only
// The one body-edit path for a node card: `applyNodeBody` turns a mode + optional datum into a
// validated `SZNodeBody` and lands it through `setNodeBody` (the previews' store-write →
// stale-thumb-drop → persist → watch-set-refresh choreography). Every caller — the MCP tool, the
// photo toggle, the plugs fold — resolves through it. Also home of `cardHost`, the controls mounts.
import Foundation
import SZCore
import SZUI

extension SZHost {
    struct NodeBodyError: Error, CustomStringConvertible {
        let description: String
    }

    /// Controls mounts (compile/load lifecycle, per-node instances, card channels —
    /// SZCardHostController). Created on first access.
    var cardHost: SZCardHostController {
        if let cardHostStorage { return cardHostStorage }
        let controller = SZCardHostController(host: self)
        cardHostStorage = controller
        return controller
    }

    /// Whether `node`'s folder holds a `Card.swift` right now.
    func nodeHasCardSource(_ id: SZNodeID) -> Bool {
        guard let projectURL = loadedProjectURL else { return false }
        return FileManager.default.fileExists(atPath: SZProjectIO.cardSourceURL(projectURL: projectURL, nodeID: id).path)
    }

    /// Resolve and apply a body edit. Rules:
    /// - `.none`: compact card.
    /// - `.preview`: `port` must be a texture output; omitted, `preferredTextureOutput` picks one
    ///   (the same pick the card's auto-preview shows). No texture output → rejected, so the
    ///   persisted body is always renderable.
    /// `plugs` is orthogonal and carried forward unless overridden. Returns the applied body.
    @discardableResult
    func applyNodeBody(node id: SZNodeID, mode: SZNodeBodyMode, port: String? = nil,
                       plugs: Bool? = nil, origin: SZMutationOrigin = .user) throws -> SZNodeBody {
        guard let node = store.project?.graph.node(id: id) else { throw NodeBodyError(description: "no node \(id)") }
        // Body is a generated-card affordance: a prompt card is a single field with no body region.
        guard node.kind == .generated else {
            throw NodeBodyError(description: "node \(id) is a prompt card — it has no body region")
        }
        var body: SZNodeBody
        switch mode {
        case .none:
            body = SZNodeBody(mode: .none)
        case .preview:
            let outputs = node.contract?.outputs ?? []
            if let port {
                guard outputs.contains(where: { $0.name == port && $0.type == .texture }) else {
                    throw NodeBodyError(description: "node \(id) has no texture output port '\(port)'")
                }
                body = SZNodeBody(mode: .preview, previewPort: port)
            } else if let port = outputs.preferredTextureOutput?.name {
                body = SZNodeBody(mode: .preview, previewPort: port)
            } else {
                throw NodeBodyError(description: "node \(id) has no texture output to preview")
            }
        }
        body.plugs = plugs ?? node.body?.plugs
        guard setNodeBody(node: id, body: body, origin: origin) else {
            throw NodeBodyError(description: status)
        }
        return body
    }
}
