import XCTest
import Cocoa
import Carbon.HIToolbox
@testable import ComputerUseHelper

// Opt in with OCU_SECURE_INPUT_FIXTURE set to the absolute path of KeyboardReceiver.swift.
final class SecureInputFixtureTests: XCTestCase {
    func testBackgroundKeyboardReceipt() throws {
        guard let source = ProcessInfo.processInfo.environment["OCU_SECURE_INPUT_FIXTURE"] else {
            throw XCTSkip("Requires an authorized background fixture run")
        }
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = dir.appendingPathComponent("Receiver.app")
        let bin = app.appendingPathComponent("Contents/MacOS/Receiver")
        let counts = dir.appendingPathComponent("counts.json")
        try files.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = try Process.run(URL(fileURLWithPath: executable), arguments: arguments)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        }
        try run("/usr/bin/xcrun", ["swiftc", source, "-o", bin.path])
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "local.ocu.receiver.\(UUID().uuidString)", "CFBundleExecutable": "Receiver",
            "CFBundlePackageType": "APPL", "LSBackgroundOnly": true
        ], format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        func state() throws -> [Int] {
            let windows = try XCTUnwrap(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]])
            return [Int(try XCTUnwrap(NSWorkspace.shared.frontmostApplication).processIdentifier)] +
                windows.filter { $0["kCGWindowLayer"] as? Int == 0 }.compactMap { $0["kCGWindowNumber"] as? Int }
        }
        func idle() -> Bool {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: UInt32.max)!) > 2
        }
        guard idle(), IsSecureEventInputEnabled() else { throw XCTSkip("Requires idle HID and Secure Event Input") }
        let before = try state()
        try run("/usr/bin/open", ["-g", "-n", app.path])
        for _ in 0..<60 where !files.fileExists(atPath: counts.path) { usleep(50000) }
        func read() throws -> [String: Int] { try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: counts)) }
        let pid = pid_t(try XCTUnwrap(read()["pid"]))
        let target = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        guard target.bundleURL?.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path else {
            return XCTFail("Unexpected receiver")
        }
        defer {
            try? files.removeItem(at: counts)
            for _ in 0..<40 where !target.isTerminated { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(target.isTerminated)
            XCTAssertEqual(try? state(), before)
        }
        func validate() throws {
            guard idle(), !target.isTerminated, !target.isActive, try state() == before, IsSecureEventInputEnabled() else {
                throw CocoaError(.userCancelled)
            }
        }
        let sender = NativeKeyboardInput()
        defer { sender.stopObservers() }
        sender.configureJournal(dir.appendingPathComponent("audit.jsonl"))
        let id = try sender.send(.shortcut(["Down"]), pid: pid, window: nil, receiver: nil, validate: validate)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let receipt = try XCTUnwrap(sender.receipts([id]).first)
        XCTAssertEqual(try read(), ["pid": Int(pid), "down": 1, "up": 1])
        XCTAssertEqual(receipt.posted_event_count, 2)
        XCTAssertEqual(receipt.received_event_count, 0)
        XCTAssertEqual(try state(), before)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any])
        XCTAssertEqual(json["reason"] as? String, "keyboard_effect_unobservable_secure_input")
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let holder = try XCTUnwrap(session?["kCGSSessionSecureInputPID"] as? Int)
        XCTAssertEqual(json["secure_input_pid"] as? Int, holder)
        XCTAssertFalse((json["secure_input_process"] as? String ?? "").isEmpty)
        print("Secure input holder", holder, json["secure_input_process"] ?? "unknown")

        // Exercise the same merge that runs after the Accessibility readback.
        let repo = URL(fileURLWithPath: source).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let module = repo.appendingPathComponent("packages/engine/computer-use-action-result.mjs")
        try run("/usr/bin/env", ["node", "--input-type=module", "-e", """
            import assert from 'node:assert/strict';
            const { applyInputDelivery, conciseActionResult } = await import(process.argv[1]);
            const receipt = JSON.parse(process.argv[2]);
            const action = { status: 'unconfirmed', code: 'keyboard_effect_unobserved', input_trace_ids: [receipt.trace_id] };
            applyInputDelivery(action, [receipt]);
            const result = conciseActionResult(action);
            assert.equal(result.status, 'unconfirmed');
            assert.equal(result.code, 'keyboard_effect_unobservable_secure_input');
            assert.equal(result.secure_input_pid, receipt.secure_input_pid);
            assert.equal(result.secure_input_process, receipt.secure_input_process);
            """, module.absoluteString, String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)])
    }
}
