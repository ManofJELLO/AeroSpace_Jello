@testable import AppBundle
import Foundation
import Testing

@MainActor
@Suite(.serializedGlobally)
struct SavedLayoutTest {
    init() { setUpWorkspacesForTests() }

    @Test func testTheTreeSurvivesARoundTripThroughJson() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        root.layout = .master
        root.master = MasterState(placement: .end, count: 2, fraction: 0.63)
        TestWindow.new(id: 1, parent: root, adaptiveWeight: 1)
        let nested = TilingContainer(parent: root, adaptiveWeight: 2, .v, .tiles, index: INDEX_BIND_LAST)
        TestWindow.new(id: 2, parent: nested, adaptiveWeight: 1)
        TestWindow.new(id: 3, parent: nested, adaptiveWeight: 3)

        let saved = SavedWorkspace(name: workspace.name, root: FrozenContainer(root), floatingWindowIds: [9])
        let decoded = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved))

        assertEquals(decoded.name, workspace.name)
        assertEquals(decoded.floatingWindowIds, [9])
        assertEquals(decoded.root.layout, .master)
        // The master settings are the part most easily lost in serialization, and losing them silently reverts a
        // configured master layout to its defaults on every restart
        assertEquals(decoded.root.master, MasterState(placement: .end, count: 2, fraction: 0.63))
        assertEquals(decoded.root.children.count, 2)
        switch decoded.root.children[1] {
            case .container(let c):
                assertEquals(c.orientation, .v)
                assertEquals(c.weight, 2)
                assertEquals(c.children.count, 2)
                switch c.children[1] {
                    case .window(let w):
                        assertEquals(w.id, 3)
                        assertEquals(w.weight, 3)
                    case .container: Issue.record(Comment(rawValue: "expected a window"))
                }
            case .window: Issue.record(Comment(rawValue: "expected a container"))
        }
    }

    @Test func testAWindowMissingFromTheSnapshotIsTiledRatherThanOrphaned() async throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let known = TestWindow.new(id: 1, parent: root)
        let snapshot = FrozenContainer(root)

        // Opened while AeroSpace was down, so startup bound it to the workspace but the snapshot has never heard
        // of it. Detaching the old root would strand it outside every workspace, where no command can reach it
        let newcomer = TestWindow.new(id: 2, parent: root)

        let prevRoot = workspace.rootTilingContainer
        let potentialOrphans = prevRoot.allLeafWindowsRecursive
        restoreTreeRecursive(frozenContainer: snapshot, parent: workspace, index: INDEX_BIND_LAST, skipUnrestorableWindows: true)
        prevRoot.unbindFromParent()
        try await tileWindowsTheSnapshotDidNotClaim(potentialOrphans, on: workspace)

        let tiled = workspace.rootTilingContainer.allLeafWindowsRecursive.map(\.windowId).toSet()
        assertTrue(tiled.contains(known.windowId))
        #expect(tiled.contains(newcomer.windowId), "the window absent from the snapshot was dropped")
        assertNotNil(newcomer.parent)
    }

    @Test func testARebuiltTreeMatchesTheOneItWasSavedFrom() throws {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        root.layout = .tiles
        TestWindow.new(id: 1, parent: root)
        let nested = TilingContainer(parent: root, adaptiveWeight: 1, .v, .tiles, index: INDEX_BIND_LAST)
        TestWindow.new(id: 2, parent: nested)
        TestWindow.new(id: 3, parent: nested)

        let frozen = FrozenContainer(root)
        let encoded = try JSONEncoder().encode(frozen)
        let decoded = try JSONDecoder().decode(FrozenContainer.self, from: encoded)

        // Flatten both to the same shape: what matters is that the ids come back in the same nesting
        func shape(_ node: FrozenTreeNode) -> String {
            switch node {
                case .window(let w): "\(w.id)"
                case .container(let c): "(" + c.children.map(shape).joined(separator: " ") + ")"
            }
        }
        assertEquals(shape(.container(decoded)), shape(.container(frozen)))
        assertEquals(shape(.container(decoded)), "(1 (2 3))")
    }

    @Test func testASnapshotFromBeforeMruOrderWasSavedStillDecodes() throws {
        let root = Workspace.get(byName: name).rootTilingContainer
        TestWindow.new(id: 1, parent: root)
        TilingContainer(parent: root, adaptiveWeight: 1, .v, .tiles, index: INDEX_BIND_LAST).apply {
            TestWindow.new(id: 2, parent: $0)
        }
        // Strip the key everywhere, to get what an older build left behind for the first launch after an upgrade
        func strip(_ json: Any) -> Any {
            if var dict = json as? [String: Any] {
                dict["childIndicesInMruOrder"] = nil
                return dict.mapValues(strip)
            }
            if let array = json as? [Any] { return array.map(strip) }
            return json
        }
        let current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FrozenContainer(root)))
        let old = try JSONSerialization.data(withJSONObject: strip(current))
        #expect(!String(decoding: old, as: UTF8.self).contains("childIndicesInMruOrder"))

        let decoded = try JSONDecoder().decode(FrozenContainer.self, from: old)
        assertEquals(decoded.children.count, 2)
        assertEquals(decoded.childIndicesInMruOrder, [])
    }

    @Test func testMruOrderSurvivesDroppingAWindowFromTheSnapshot() {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let window1 = TestWindow.new(id: 1, parent: root)
        let window2 = TestWindow.new(id: 2, parent: root)
        let window3 = TestWindow.new(id: 3, parent: root)
        window3.markAsMostRecentChild()
        window2.markAsMostRecentChild()

        let snapshot = FrozenContainer(root).mapWindowIds { $0 == window1.windowId ? nil : $0 }
        let prevRoot = workspace.rootTilingContainer
        restoreTreeRecursive(frozenContainer: snapshot, parent: workspace, index: INDEX_BIND_LAST, skipUnrestorableWindows: true)
        prevRoot.unbindFromParent()

        assertEquals(workspace.rootTilingContainer.children.map { ($0 as? Window)?.windowId }, [window2.windowId, window3.windowId])
        #expect(workspace.rootTilingContainer.mostRecentChild === window2)
    }

    @Test func testMruOrderSurvivesSkippingAWindowThatIsGone() {
        let workspace = Workspace.get(byName: name)
        let root = workspace.rootTilingContainer
        let window1 = TestWindow.new(id: 1, parent: root)
        let window2 = TestWindow.new(id: 2, parent: root)
        let window3 = TestWindow.new(id: 3, parent: root)
        window3.markAsMostRecentChild()
        window2.markAsMostRecentChild()

        let snapshot = FrozenContainer(root)
        window1.unbindFromParent()
        let prevRoot = workspace.rootTilingContainer
        restoreTreeRecursive(frozenContainer: snapshot, parent: workspace, index: INDEX_BIND_LAST, skipUnrestorableWindows: true)
        prevRoot.unbindFromParent()

        assertEquals(workspace.rootTilingContainer.children.map { ($0 as? Window)?.windowId }, [window2.windowId, window3.windowId])
        #expect(workspace.rootTilingContainer.mostRecentChild === window2)
    }
}
