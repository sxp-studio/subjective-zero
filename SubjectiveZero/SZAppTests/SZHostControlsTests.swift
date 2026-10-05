// SPDX-License-Identifier: AGPL-3.0-only
// Controls panels, the host half: which node a `.controls` tile belongs to, its title, and that a
// tile never outlives its node. Mounting the controls needs a project on disk + swiftc, so that
// path is exercised by the live drive, not here.
import Foundation
import Testing
import SZCore
@testable import SubjectiveZero

@MainActor
struct SZHostControlsTests {
    private func node(_ title: String) -> SZNode {
        SZNode(kind: .generated, title: title,
               contract: SZNodeContract(title: title, sfSymbol: "s", summary: "",
                                        outputs: [SZPort(name: "output", type: .texture)]),
               position: SZPoint(x: 0, y: 0))
    }

    /// A host with `nodes`, and a Controls tile already open for each of `open`.
    private func host(_ nodes: [SZNode], open: [SZNode]) -> (SZHost, [SZPanelID]) {
        let host = SZHost()
        host.store.setProject(SZProject(name: "t", graph: SZGraph(nodes: nodes)))
        var ids: [SZPanelID] = []
        for (index, node) in open.enumerated() {
            let id = SZPanelID(.controls, instance: index)
            host.controlsPanels[id] = node.id
            host.panelLayout.insertPanel(id)
            ids.append(id)
        }
        return (host, ids)
    }

    @Test func aPanelIsTitledAfterItsNode() {
        let pin = node("Corner Pin"), midi = node("MIDI Input")
        let (host, ids) = host([pin, midi], open: [pin, midi])
        #expect(host.panelTitle(ids[0]) == "Controls · Corner Pin")
        #expect(host.panelTitle(ids[1]) == "Controls · MIDI Input")
        #expect(host.controlsPanel(for: midi.id) == ids[1])
    }

    @Test func twoNodesWithOneTitleAreNumberedInTheOrderTheyWereAdded() {
        let first = node("Corner Pin"), other = node("Blur"), second = node("Corner Pin")
        let (host, ids) = host([first, other, second], open: [second, first])
        #expect(host.panelTitle(ids[0]) == "Controls · Corner Pin 2")
        #expect(host.panelTitle(ids[1]) == "Controls · Corner Pin 1")
        // Renaming one ends the collision, and both numbers go.
        _ = host.updateNodeContent(id: second.id, title: "Left Wall", origin: .user)
        #expect(host.panelTitle(ids[0]) == "Controls · Left Wall")
        #expect(host.panelTitle(ids[1]) == "Controls · Corner Pin")
    }

    @Test func aNodeWithoutACardSourceHasNoControlsToOpen() {
        let pin = node("Corner Pin")
        let (host, _) = host([pin], open: [])
        #expect(!host.openControls(node: pin.id))
        #expect(host.controlsPanels.isEmpty)
        #expect(!host.panelLayout.presentIDs.contains { $0.kind == .controls })
    }

    @Test func closingTheTileForgetsItsNode() {
        let pin = node("Corner Pin")
        let (host, ids) = host([pin], open: [pin])
        host.closePanel(ids[0])
        #expect(host.controlsPanel(for: pin.id) == nil)
        #expect(!host.panelLayout.contains(ids[0]))
    }

    @Test func deletingTheNodeClosesItsPanel() {
        let pin = node("Corner Pin"), midi = node("MIDI Input")
        let (host, ids) = host([pin, midi], open: [pin, midi])
        #expect(host.deleteNode(id: pin.id, origin: .user))
        host.syncControlsPanels()
        #expect(host.controlsPanels == [ids[1]: midi.id])
        #expect(!host.panelLayout.contains(ids[0]))
        #expect(host.panelLayout.contains(ids[1]))
    }

    @Test func aTileNobodyOwnsIsDropped() {
        // A layout saved while another project was open can carry a Controls tile.
        let pin = node("Corner Pin")
        let (host, _) = host([pin], open: [])
        let stray = SZPanelID(.controls, instance: 3)
        host.panelLayout.insertPanel(stray)
        host.syncControlsPanels()
        #expect(!host.panelLayout.contains(stray))
    }

    @Test func aBareControlsTileCannotBeShownOrCloned() {
        let pin = node("Corner Pin")
        let (host, ids) = host([pin], open: [pin])
        host.showPanel(SZPanelID(.controls, instance: 5))
        #expect(!host.panelLayout.contains(SZPanelID(.controls, instance: 5)))
        #expect(!host.canClonePanel(ids[0]))
        #expect(host.canPopOutPanel(ids[0]))
    }
}
