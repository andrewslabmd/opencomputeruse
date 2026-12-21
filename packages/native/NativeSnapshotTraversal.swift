import ApplicationServices
import Foundation

// AX ancestry expresses ownership, not visual clipping. Sheets and menus can
// extend past their owning window. Only scroll viewports clip their content;
// nested scroll viewports inherit the intersection, not a fresh larger region.
enum NativeSnapshotViewport {
    static let independent: Set<String> = ["AXWindow", "AXSheet", "AXMenu"]
    /// The clipping that applies to a node itself. Independent UI listed under
    /// a scroll viewport (Finder lists an icon's context menu inside its icon
    /// view) is not clipped by it.
    static func own(role: String, inherited: CGRect?) -> CGRect? {
        independent.contains(role) ? nil : inherited
    }
    static func children(role: String, frame: CGRect?, inherited: CGRect?) -> CGRect? {
        if independent.contains(role) { return nil }
        guard role == "AXScrollArea", let frame else { return inherited }
        return inherited.map { $0.intersection(frame) } ?? frame
    }
}

// Compare native handles, not just their hash. Distinct AX objects can collide.
struct NativeSnapshotElement: Hashable {
    let element: AXUIElement
    static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

struct NativeSnapshotBudget {
    let deadline: Date?
    let maxNodes: Int?
    let now: () -> Date

    init(deadline: Date? = nil, maxNodes: Int? = nil, now: @escaping () -> Date = Date.init) {
        self.deadline = deadline
        self.maxNodes = maxNodes
        self.now = now
    }

    func exceeded(nodeCount: Int) -> String? {
        if let maxNodes, nodeCount >= maxNodes { return "node_budget" }
        if let deadline, now() >= deadline { return "time_budget" }
        return nil
    }
}

struct NativeSnapshotRetryPolicy {
    let maxRestarts: Int
    let budget: NativeSnapshotBudget

    func shouldRetry(restarts: Int) -> Bool {
        restarts < maxRestarts && budget.exceeded(nodeCount: 0) == nil
    }
}

struct NativeSnapshotTraversalResult<Output> {
    let trees: [Output?]
    let truncated: Bool
    let truncationReason: String?
    let omittedChildrenCount: Int
}

private struct VisitedSnapshotNode<Element, Input> {
    let element: Element
    let input: Input
    let depth: Int
    var childIndices: [Int] = []
    var omittedChildren = 0
}

// Iterative breadth-first collection avoids a traversal depth ceiling and native
// stack growth, inventories every root before entering document content, and
// preserves window chrome and top-level controls across windows if a wall-clock
// budget stops collection early. Nothing is published if a read/cancellation
// fails; cycles and shared references are visited once.
struct NativeSnapshotTraversal<Element: Hashable, Input, Output> {
    let checkCancellation: () throws -> Void
    let read: (Element, Input?) throws -> Input
    let children: (Input) -> [Element]
    let encode: (Element, Input, Int, [Output], Int) throws -> Output?
    let budget: NativeSnapshotBudget

    init(
        checkCancellation: @escaping () throws -> Void,
        read: @escaping (Element, Input?) throws -> Input,
        children: @escaping (Input) -> [Element],
        encode: @escaping (Element, Input, Int, [Output]) throws -> Output?,
        budget: NativeSnapshotBudget = .init()
    ) {
        self.checkCancellation = checkCancellation
        self.read = read
        self.children = children
        self.encode = { element, input, depth, children, _ in try encode(element, input, depth, children) }
        self.budget = budget
    }

    init(
        checkCancellation: @escaping () throws -> Void,
        read: @escaping (Element, Input?) throws -> Input,
        children: @escaping (Input) -> [Element],
        encodeWithTruncation: @escaping (Element, Input, Int, [Output], Int) throws -> Output?,
        budget: NativeSnapshotBudget = .init()
    ) {
        self.checkCancellation = checkCancellation
        self.read = read
        self.children = children
        self.encode = encodeWithTruncation
        self.budget = budget
    }

    func collect(_ roots: [Element]) throws -> [Output?] {
        try collectResult(roots).trees
    }

    func collectResult(_ roots: [Element]) throws -> NativeSnapshotTraversalResult<Output> {
        var seen = Set<Element>()
        var nodes: [VisitedSnapshotNode<Element, Input>] = []
        var rootIndices: [Int] = []
        for root in roots {
            try checkCancellation()
            guard seen.insert(root).inserted else {
                throw NativeProcessIdentityFailure(message: "The snapshot contains duplicate window roots.")
            }
            let input = try read(root, nil)
            let index = nodes.count
            nodes.append(VisitedSnapshotNode(element: root, input: input, depth: 0))
            rootIndices.append(index)
        }
        var queue: [(parentIndex: Int, element: Element)] = []
        for rootIndex in rootIndices {
            for child in children(nodes[rootIndex].input) where seen.insert(child).inserted {
                queue.append((parentIndex: rootIndex, element: child))
            }
        }
        var head = 0
        var truncationReason: String?
        while head < queue.count {
            try checkCancellation()
            if let reason = budget.exceeded(nodeCount: nodes.count) {
                truncationReason = reason
                break
            }
            let item = queue[head]
            head += 1
            let input = try read(item.element, nodes[item.parentIndex].input)
            let index = nodes.count
            nodes.append(VisitedSnapshotNode(element: item.element, input: input, depth: nodes[item.parentIndex].depth + 1))
            nodes[item.parentIndex].childIndices.append(index)
            for child in children(input) where seen.insert(child).inserted {
                queue.append((parentIndex: index, element: child))
            }
        }
        var omittedChildrenCount = 0
        if head < queue.count {
            for remaining in head ..< queue.count {
                nodes[queue[remaining].parentIndex].omittedChildren += 1
                omittedChildrenCount += 1
            }
        }
        var encoded = Array<Output?>(repeating: nil, count: nodes.count)
        for index in stride(from: nodes.count - 1, through: 0, by: -1) {
            try checkCancellation()
            let node = nodes[index]
            let childOutputs = node.childIndices.compactMap { encoded[$0] }
            encoded[index] = try encode(node.element, node.input, node.depth, childOutputs, node.omittedChildren)
        }
        return NativeSnapshotTraversalResult(
            trees: rootIndices.map { encoded[$0] },
            truncated: truncationReason != nil,
            truncationReason: truncationReason,
            omittedChildrenCount: omittedChildrenCount
        )
    }
}

// The request file is the existing caller's cancellation token. IPC timeout,
// disconnect or broker death removes it or changes the owner identity.
struct NativeRequestCancellation {
    let requestURL: URL
    let owner: NativeProcessIdentity
    let parentPID: pid_t

    func check() throws {
        guard FileManager.default.fileExists(atPath: requestURL.path),
              try NativeProcessIdentity.read(owner.pid) == owner,
              try NativeProcessIdentity.read(parentPID) != nil else {
            throw NativeProcessIdentityFailure(message: "The native request was cancelled or its owner exited.")
        }
    }
}
