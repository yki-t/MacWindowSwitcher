import os

private let logSubsystem = "local.window-switcher"

let hotKeyLogger = Logger(subsystem: logSubsystem, category: "hotkey")
let switcherLogger = Logger(subsystem: logSubsystem, category: "switcher")
let spaceLogger = Logger(subsystem: logSubsystem, category: "space")

extension Duration {
    var milliseconds: Int {
        Int(components.seconds) * 1000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}

// Unsigned subtraction traps on underflow. A clock read on another thread
// can be later than the value that this thread read before.
func elapsedNanoseconds(since earlier: UInt64, now: UInt64) -> UInt64 {
    now > earlier ? now - earlier : 0
}

// Int(_:) traps on NaN, infinity and out of range values.
func clampedInt(_ value: Double) -> Int {
    guard value.isFinite else { return -1 }
    return Int(max(-1e15, min(1e15, value)))
}
