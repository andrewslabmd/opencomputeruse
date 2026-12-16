import Cocoa

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.finishLaunching()
let file = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("counts.json")
var counts = ["pid": Int(getpid()), "down": 0, "up": 0]
func report() throws {
    try JSONEncoder().encode(counts).write(to: file, options: .atomic)
}
try report()
let deadline = Date().addingTimeInterval(8)
while Date() < deadline && FileManager.default.fileExists(atPath: file.path) {
    guard let event = app.nextEvent(matching: [.keyDown, .keyUp], until: Date().addingTimeInterval(0.1),
                                    inMode: .default, dequeue: true) else { continue }
    counts[event.type == .keyDown ? "down" : "up", default: 0] += 1
    try report()
}
