import XCTest
@testable import ComputerUseHelper

final class NativeSnapshotTraversalTests: XCTestCase {
    struct Handle: Hashable {
        let id: Int
        func hash(into hasher: inout Hasher) { hasher.combine(0) }
    }
    func testWideLargeDocumentCannotDropControlsOrSecondWindowDespiteHashCollisions() throws {
        let graph = [0: Array(2...6002), 1: [6003]]
        var reads: [Int] = []
        let traversal = NativeSnapshotTraversal<Handle, Int, [Int]>(checkCancellation: {}, read: { h, _ in reads.append(h.id); return h.id },
            children: { (graph[$0] ?? []).map { Handle(id: $0) } }, encode: { h, _, _, children in [h.id] + children.flatMap { $0 } })
        let result = try traversal.collect([Handle(id: 0), Handle(id: 1)])
        XCTAssertEqual(Array(reads.prefix(2)), [0, 1])
        XCTAssertEqual(result[0]?.count, 6002)
        XCTAssertEqual(result[0]?.last, 6002)
        XCTAssertEqual(result[1], [1, 6003])
        XCTAssertEqual(Set(reads).count, 6004)
    }
    func testDeepTreeAndCyclesTerminateWithoutDroppingUniqueNodes() throws {
        let traversal = NativeSnapshotTraversal<Int, Int, [Int]>(checkCancellation: {}, read: { n, _ in n },
            children: { $0 < 150 ? [$0 + 1] : [0] }, encode: { n, _, _, children in [n] + children.flatMap { $0 } })
        XCTAssertEqual(try traversal.collect([0])[0], Array(0...150))
    }
    func testCancelledReadDoesNotPublishPartialTree() {
        var reads = 0
        let traversal = NativeSnapshotTraversal<Int, Int, Int>(checkCancellation: {
            if reads == 3 { throw NativeProcessIdentityFailure(message: "cancelled") }
        }, read: { n, _ in reads += 1; return n }, children: { [$0 + 1] }, encode: { n, _, _, _ in n })
        XCTAssertThrowsError(try traversal.collect([0]))
        XCTAssertEqual(reads, 3)
    }
    func testNativeReadErrorFailsWholeCapture() {
        let traversal = NativeSnapshotTraversal<Int, Int, Int>(checkCancellation: {}, read: { n, _ in
            if n == 2 { throw NativeProcessIdentityFailure(message: "provider unavailable") }; return n
        }, children: { $0 == 0 ? [2] : [] }, encode: { n, _, _, _ in n })
        XCTAssertThrowsError(try traversal.collect([0, 1]))
    }
    func testRequestCancellationChecksExistingFileAndExactLiveOwner() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: url); defer { try? FileManager.default.removeItem(at: url) }
        let identity = try XCTUnwrap(NativeProcessIdentity.read(getpid()))
        let token = NativeRequestCancellation(requestURL: url, owner: identity, parentPID: getpid())
        try token.check()
        let wrongOwner = NativeProcessIdentity(pid: identity.pid, uid: identity.uid,
            startSeconds: identity.startSeconds + 1, startMicroseconds: identity.startMicroseconds)
        XCTAssertThrowsError(try NativeRequestCancellation(requestURL: url, owner: wrongOwner, parentPID: getpid()).check())
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try token.check())
    }
    func testTimeBudgetReturnsBoundedBreadthFirstPartialTreeWithHonestTruncation() throws {
        // Window 0 has chrome (10) + web area (20); web area has a huge table (21) with 1,000 rows
        // alongside sibling controls (22, 23). Window 1 has a sibling panel control (30).
        let tableRows = Array(100...1099)
        var graph: [Int: [Int]] = [
            0: [10, 20],
            10: [11, 12],
            20: [21, 22, 23],
            21: tableRows,
            1: [30],
        ]
        for row in tableRows { graph[row] = [row + 2000] }
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var elapsed: TimeInterval = 0
        var reads: [Int] = []
        var omittedByNode: [Int: Int] = [:]
        let budget = NativeSnapshotBudget(deadline: start.addingTimeInterval(10), now: { start.addingTimeInterval(elapsed) })
        let traversal = NativeSnapshotTraversal<Int, Int, [Int]>(
            checkCancellation: {},
            read: { n, _ in
                reads.append(n)
                elapsed += 1
                return n
            },
            children: { graph[$0] ?? [] },
            encodeWithTruncation: { n, _, _, children, omitted in
                omittedByNode[n] = omitted
                return [n] + children.flatMap { $0 }
            },
            budget: budget
        )
        let result = try traversal.collectResult([0, 1])
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.truncationReason, "time_budget")
        // 10 reads fit before elapsed hits the 10s deadline:
        // roots [0, 1], depth-1 [10, 20, 30], depth-2 [11, 12, 21, 22, 23].
        // Breadth-first preserves both windows, toolbar, and web siblings before descending into the 1,000-row table.
        XCTAssertEqual(reads, [0, 1, 10, 20, 30, 11, 12, 21, 22, 23])
        XCTAssertEqual(result.trees[0], [0, 10, 11, 12, 20, 21, 22, 23])
        XCTAssertEqual(result.trees[1], [1, 30])
        XCTAssertEqual(omittedByNode[21], 1000)
        XCTAssertEqual(omittedByNode[0], 0)
        XCTAssertEqual(omittedByNode[10], 0)
        XCTAssertEqual(omittedByNode[20], 0)
        XCTAssertEqual(result.omittedChildrenCount, 1000)
    }
    func testCompletingExactlyAtBudgetWithoutQueuedChildrenIsNotTruncated() throws {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var elapsed: TimeInterval = 0
        let budget = NativeSnapshotBudget(deadline: start.addingTimeInterval(3), now: { start.addingTimeInterval(elapsed) })
        let traversal = NativeSnapshotTraversal<Int, Int, [Int]>(
            checkCancellation: {},
            read: { n, _ in elapsed += 1; return n },
            children: { $0 == 0 ? [1, 2] : [] },
            encodeWithTruncation: { n, _, _, children, omitted in
                XCTAssertEqual(omitted, 0)
                return [n] + children.flatMap { $0 }
            },
            budget: budget
        )
        let result = try traversal.collectResult([0])
        XCTAssertFalse(result.truncated)
        XCTAssertNil(result.truncationReason)
        XCTAssertEqual(result.omittedChildrenCount, 0)
        XCTAssertEqual(result.trees[0], [0, 1, 2])
    }
    func testRetryPolicyCapsRestartsAndStopsAtDeadline() {
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var elapsed: TimeInterval = 0
        let policy = NativeSnapshotRetryPolicy(
            maxRestarts: 3,
            budget: NativeSnapshotBudget(deadline: start.addingTimeInterval(15), now: { start.addingTimeInterval(elapsed) })
        )
        XCTAssertTrue(policy.shouldRetry(restarts: 0))
        XCTAssertTrue(policy.shouldRetry(restarts: 2))
        XCTAssertFalse(policy.shouldRetry(restarts: 3))
        elapsed = 15
        XCTAssertFalse(policy.shouldRetry(restarts: 0))
    }
}
