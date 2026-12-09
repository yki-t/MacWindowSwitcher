import Foundation
import os

private let stallThreshold: UInt64 = 2_000_000_000

// Tells if the main thread runs its queue. A background timer posts a block
// to the main queue, and the block stores the time. The watchdog in HotKey
// runs on the main thread and cannot report a stall of that thread.
final class MainThreadMonitor {
    private struct State {
        var lastAnswer = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var pending = false
        var reported = false
    }

    private let queue = DispatchQueue(label: "WindowSwitcher.MainThreadMonitor", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var timer: DispatchSourceTimer?

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    deinit {
        timer?.cancel()
    }

    private func tick() {
        // A stalled main thread would otherwise get one block for each tick.
        let post = state.withLock { state -> Bool in
            if state.pending { return false }
            state.pending = true
            return true
        }
        if post { DispatchQueue.main.async { [weak self] in self?.answered() } }
        let stalledFor = state.withLock { state -> UInt64? in
            let age = elapsedNanoseconds(since: state.lastAnswer, now: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
            guard age > stallThreshold, !state.reported else { return nil }
            state.reported = true
            return age
        }
        if let stalledFor {
            switcherLogger.fault("the main thread does not respond for \(stalledFor / 1_000_000) ms")
        }
    }

    private func answered() {
        let recovered = state.withLock { state -> UInt64? in
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let age = elapsedNanoseconds(since: state.lastAnswer, now: now)
            let wasReported = state.reported
            state.lastAnswer = now
            state.pending = false
            state.reported = false
            return wasReported ? age : nil
        }
        if let recovered {
            switcherLogger.notice("the main thread responds again after \(recovered / 1_000_000) ms")
        }
    }
}
