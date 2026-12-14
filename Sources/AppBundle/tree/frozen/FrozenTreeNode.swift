import AppKit
import Common

enum FrozenTreeNode: Codable, Sendable {
    case container(FrozenContainer)
    case window(FrozenWindow)
}

struct FrozenContainer: Codable, Sendable {
    let children: [FrozenTreeNode]
    let childIndicesInMruOrder: [Int]
    let layout: Layout
    let orientation: Orientation
    let weight: CGFloat
    let master: MasterState

    @MainActor init(_ container: TilingContainer) {
        children = container.children.map {
            switch $0.nodeCases {
                case .window(let w): .window(FrozenWindow(w))
                case .tilingContainer(let c): .container(FrozenContainer(c))
                case .workspace,
                     .monitor,
                     .workspacesContainer,
                     .floatingWindowsContainer,
                     .macosMinimizedWindowsContainer,
                     .macosHiddenAppsWindowsContainer,
                     .macosFullscreenWindowsContainer,
                     .macosPopupWindowsContainer:
                    illegalChildParentRelation(child: $0, parent: container)
            }
        }
        childIndicesInMruOrder = container._mruChildren.compactMap { container.children.firstIndex(of: $0) }
        layout = container.layout
        orientation = container.orientation
        weight = getWeightOrNil(container) ?? 1
        master = container.master
    }

    private init(
        children: [FrozenTreeNode],
        childIndicesInMruOrder: [Int],
        layout: Layout,
        orientation: Orientation,
        weight: CGFloat,
        master: MasterState,
    ) {
        self.children = children
        self.childIndicesInMruOrder = childIndicesInMruOrder
        self.layout = layout
        self.orientation = orientation
        self.weight = weight
        self.master = master
    }

    /// Rewrites every window id with `transform`, dropping the windows it returns `nil` for
    func mapWindowIds(_ transform: (OpaqueWindowId) -> OpaqueWindowId?) -> FrozenContainer {
        var newChildren: [FrozenTreeNode] = []
        // Dropping a window shifts every later sibling down, so the MRU indices have to follow
        var newIndexOf: [Int: Int] = [:]
        for (oldIndex, child) in children.enumerated() {
            let mapped: FrozenTreeNode? = switch child {
                case .window(let w): transform(w.id).map { .window(FrozenWindow(id: $0, weight: w.weight)) }
                case .container(let c): .container(c.mapWindowIds(transform))
            }
            guard let mapped else { continue }
            newIndexOf[oldIndex] = newChildren.count
            newChildren.append(mapped)
        }
        return FrozenContainer(
            children: newChildren,
            childIndicesInMruOrder: childIndicesInMruOrder.compactMap { newIndexOf[$0] },
            layout: layout,
            orientation: orientation,
            weight: weight,
            master: master,
        )
    }

    private enum CodingKeys: String, CodingKey {
        case children, childIndicesInMruOrder, layout, orientation, weight, master
    }

    /// ``SavedLayout`` is written by one build and read by the next, and builds before `childIndicesInMruOrder`
    /// existed didn't write it. Requiring it would fail the whole decode on the first launch after an upgrade, and
    /// lose the layout that the restore is there to keep
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        children = try c.decode([FrozenTreeNode].self, forKey: .children)
        childIndicesInMruOrder = try c.decodeIfPresent([Int].self, forKey: .childIndicesInMruOrder) ?? []
        layout = try c.decode(Layout.self, forKey: .layout)
        orientation = try c.decode(Orientation.self, forKey: .orientation)
        weight = try c.decode(CGFloat.self, forKey: .weight)
        master = try c.decode(MasterState.self, forKey: .master)
    }
}

struct FrozenWindow: Codable, Sendable {
    let id: OpaqueWindowId
    let weight: CGFloat

    @MainActor init(_ window: Window) {
        id = window.windowId
        weight = getWeightOrNil(window) ?? 1
    }

    fileprivate init(id: OpaqueWindowId, weight: CGFloat) {
        self.id = id
        self.weight = weight
    }
}

@MainActor private func getWeightOrNil(_ node: TreeNode) -> CGFloat? {
    ((node.parent as? TilingContainer)?.weightOrientation).map { node.getWeight($0) }
}
