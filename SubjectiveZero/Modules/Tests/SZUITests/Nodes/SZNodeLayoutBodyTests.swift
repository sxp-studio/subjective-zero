// SPDX-License-Identifier: AGPL-3.0-only
// A node with controls (a `Card.swift`, shown in its Controls panel) on the canvas: the card is an
// ordinary one — preview, generated rows — minus the plumbing inputs its controls own; a wire into
// a plumbing input lands on the body's edge. Plus the backdrop rect the panel and the controls share.
// The Live Previews gate reaches layout as an argument; these assertions are written with it on.
import CoreGraphics
import Foundation
import Testing
@testable import SZUI
import SZCore

/// corner-pin's shape: a texture in/out with a backdrop, four corners the controls own.
private func cornerPinNode(body: SZNodeBody? = nil) -> SZNode {
    SZNode(kind: .generated, title: "T",
           contract: SZNodeContract(
            title: "T", sfSymbol: "s", summary: "",
            inputs: [SZPort(name: "input", type: .texture)] + ["tl", "tr", "br", "bl"].map { SZPort(name: $0, type: .float2) },
            outputs: [SZPort(name: "output", type: .texture, display: true)],
            card: SZCardHints(backdrop: "output", plumbing: ["tl", "tr", "br", "bl"])),
           position: SZPoint(x: 0, y: 0), body: body)
}

/// A controller's shape: no texture, one input its controls own.
private func controllerNode() -> SZNode {
    SZNode(kind: .generated, title: "T",
           contract: SZNodeContract(
            title: "T", sfSymbol: "s", summary: "",
            inputs: [SZPort(name: "source", type: .enumeration), SZPort(name: "mappings", type: .string)],
            outputs: [SZPort(name: "lastKey", type: .string)],
            card: SZCardHints(plumbing: ["mappings"])),
           position: SZPoint(x: 0, y: 0))
}

private let on = SZLayoutProbe(previewsEnabled: true)

@Suite struct SZNodeLayoutControlsTests {

    @Test func aNodeWithControlsShowsTheDefaultPreview() {
        let node = cornerPinNode()
        #expect(node.effectiveBodyMode == .preview)
        #expect(node.effectivePreviewPort == "output")
        // header 40 + preview 144 + top pad 4 + 2 rows (input, output) 48 + bottom pad 4 = 240.
        #expect(on.height(of: node) == 240)
        #expect(SZNodeLayout.width(of: node) == SZNodeLayout.width)
        // No texture output → no body region at all: header 40 + pads 8 + 2 rows 48 = 96.
        #expect(controllerNode().effectiveBodyMode == SZNodeBodyMode.none)
        #expect(on.height(of: controllerNode()) == 96)
    }

    @Test func plumbingInputsHaveNoRowAndNoSocketWhateverTheBody() {
        for body in [nil, SZNodeBody(mode: .none), SZNodeBody(mode: .preview)] {
            let node = cornerPinNode(body: body)
            #expect(SZNodeLayout.isPlumbing(node, port: "tl"))
            #expect(!SZNodeLayout.isPlumbing(node, port: "input"))
            #expect(SZNodeLayout.rowInputs(of: node).map(\.name) == ["input"])
            // Sockets: flow in/out + `input` + `output` only.
            #expect(on.sockets(of: node).filter { $0.kind == .data }.map(\.port) == ["input", "output"])
            #expect(on.socketOffset(of: node, side: .input, kind: .data, port: "input").y
                    == on.rowCenterY(of: node, row: 0))
            #expect(on.socketOffset(of: node, side: .output, kind: .data, port: "output").y
                    == on.rowCenterY(of: node, row: 1))
        }
        #expect(SZNodeLayout.rowInputs(of: controllerNode()).map(\.name) == ["source"])
    }

    @Test func wiredPlumbingInputsSpreadDownTheBodyEdge() {
        let node = cornerPinNode()
        let top = -on.height(of: node) / 2 + SZNodeLayout.headerHeight
        // Four plumbing ports over the 144pt preview: fifths of it, in contract order.
        let ys = ["tl", "tr", "br", "bl"].map { on.socketOffset(of: node, side: .input, kind: .data, port: $0).y }
        #expect(ys == [1, 2, 3, 4].map { top + 144 * CGFloat($0) / 5 })
        #expect(Set(ys).count == 4)
        // They stay connectable, so MCP and a wire in flight can still reach them.
        #expect(SZGraphCanvasModel.connectableSockets(of: node, previewsEnabled: true)
            .contains { $0.port == "br" && $0.side == .input })
    }

    @Test func backdropPortComesFromTheContractHint() {
        #expect(cornerPinNode().controlsBackdropPort == "output")
        #expect(controllerNode().controlsBackdropPort == nil)
        // The backdrop is the controls' business: hiding the card's preview does not lose it.
        #expect(cornerPinNode(body: SZNodeBody(mode: .none)).controlsBackdropPort == "output")
        // A hint naming a non-texture (or vanished) port degrades to none.
        var node = cornerPinNode()
        node.contract?.card?.backdrop = "tl"
        #expect(node.controlsBackdropPort == nil)
        node.contract?.card?.backdrop = "ghost"
        #expect(node.controlsBackdropPort == nil)
    }

    @Test func backdropRectIsCenteredAboveTheFooter() {
        // 640×480 panel, 16pt margins + 10pt gap + 28pt footer + 10pt bottom → 608×416 for the
        // image; 16:10 fits width-first: 608×380, centered in the 416: y = 16 + 18.
        let rect = SZNodeLayout.controlsBackdropRect(body: CGSize(width: 640, height: 480),
                                                   render: CGSize(width: 1280, height: 800))
        #expect(rect == CGRect(x: 16, y: 34, width: 608, height: 380))
        #expect(rect!.maxY + SZNodeLayout.backdropChrome - SZNodeLayout.backdropMargin <= 480)
        // Overscan 0.25 leaves a quarter of the picture clear on every side: the picture is
        // 1/1.5 of the plain fit, 405×253, still centered.
        let roomy = SZNodeLayout.controlsBackdropRect(body: CGSize(width: 640, height: 480),
                                                    render: CGSize(width: 1280, height: 800), overscan: 0.25)
        #expect(roomy == CGRect(x: 118, y: 98, width: 405, height: 253))
        // A tall render fits height-first and centers horizontally; it fills the height.
        let tall = SZNodeLayout.controlsBackdropRect(body: CGSize(width: 640, height: 480),
                                                   render: CGSize(width: 800, height: 1600))
        #expect(tall == CGRect(x: 216, y: 16, width: 208, height: 416))
        // Degenerate sizes yield no backdrop instead of a zero/negative rect.
        #expect(SZNodeLayout.controlsBackdropRect(body: CGSize(width: 20, height: 20), render: CGSize(width: 1, height: 1)) == nil)
        #expect(SZNodeLayout.controlsBackdropRect(body: .zero, render: CGSize(width: 1, height: 1)) == nil)
        #expect(SZNodeLayout.controlsBackdropRect(body: CGSize(width: 640, height: 480), render: .zero) == nil)
    }

    @Test func aBodySavedAsCustomReadsAsTheDefault() throws {
        // Projects saved while controls lived on the card still open.
        let json = Data(#"{"mode":"custom","custom":{"rows":9},"plugs":false}"#.utf8)
        let body = try JSONDecoder().decode(SZNodeBody.self, from: json)
        #expect(body == SZNodeBody(mode: .preview, plugs: false))
    }
}
