import AppKit
import Carbon
import os

// Private API. Symbolic hot key 1 is Cmd+Tab and 2 is Cmd+Shift+Tab. While
// they are enabled, the system switcher gets the keys before the event tap.
@_silgen_name("CGSSetSymbolicHotKeyEnabled")
func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ enabled: Bool) -> CGError

private let tabKey: Int64 = 48
private let escapeKey: Int64 = 53
private let leftKey: Int64 = 123
private let rightKey: Int64 = 124
private let hKey: Int64 = 4
private let lKey: Int64 = 37
private let heartbeatInterval: TimeInterval = 0.5
private let watchdogInterval: TimeInterval = 2
private let pendingTicksLimit = 3
private let statsInterval: Duration = .seconds(30)
// Without this limit an idle app would log a stats line every 30 s.
private let statsMaxSilence: Duration = .seconds(300)
private let slowCallbackNanoseconds: UInt64 = 100_000_000
private let carbonSignature: OSType = 0x5753_484B

private enum HotKeyAction {
    case switcher(previous: Bool)
    case switchSpace(SpaceDirection)
    case moveWindow(SpaceDirection)
    case panelCancel
    case panelStep(Int)

    var name: String {
        switch self {
        case .switcher(let previous): return previous ? "switcher previous" : "switcher next"
        case .switchSpace(let direction): return "space switch \(direction.name)"
        case .moveWindow(let direction): return "window move \(direction.name)"
        case .panelCancel: return "switcher cancel"
        case .panelStep(let delta): return delta < 0 ? "switcher step left" : "switcher step right"
        }
    }
}

private enum CarbonCondition {
    case always, switchSpace, moveWindow, panelShown
}

// While another process holds Secure Event Input, the tap gets no key down
// or key up, but Carbon hot keys still come. When the tap swallows a key, the
// Carbon hot key for it does not fire, so the two paths do not both act.
private struct CarbonHotKey {
    let name: String
    let keyCode: Int64
    let modifiers: Int
    let action: HotKeyAction
    let condition: CarbonCondition
}

// The index plus 1 is the hot key ID. Carbon matches the modifiers exactly,
// so the panel keys also have a Shift variant for a Cmd+Shift+Tab hold.
private let carbonHotKeys: [CarbonHotKey] = [
    CarbonHotKey(name: "cmd+tab", keyCode: tabKey, modifiers: cmdKey,
                 action: .switcher(previous: false), condition: .always),
    CarbonHotKey(name: "cmd+shift+tab", keyCode: tabKey, modifiers: cmdKey | shiftKey,
                 action: .switcher(previous: true), condition: .always),
    CarbonHotKey(name: "option+h", keyCode: hKey, modifiers: optionKey,
                 action: .switchSpace(.left), condition: .switchSpace),
    CarbonHotKey(name: "option+l", keyCode: lKey, modifiers: optionKey,
                 action: .switchSpace(.right), condition: .switchSpace),
    CarbonHotKey(name: "option+shift+h", keyCode: hKey, modifiers: optionKey | shiftKey,
                 action: .moveWindow(.left), condition: .moveWindow),
    CarbonHotKey(name: "option+shift+l", keyCode: lKey, modifiers: optionKey | shiftKey,
                 action: .moveWindow(.right), condition: .moveWindow),
    CarbonHotKey(name: "cmd+escape", keyCode: escapeKey, modifiers: cmdKey,
                 action: .panelCancel, condition: .panelShown),
    CarbonHotKey(name: "cmd+left", keyCode: leftKey, modifiers: cmdKey,
                 action: .panelStep(-1), condition: .panelShown),
    CarbonHotKey(name: "cmd+right", keyCode: rightKey, modifiers: cmdKey,
                 action: .panelStep(1), condition: .panelShown),
    CarbonHotKey(name: "cmd+shift+escape", keyCode: escapeKey, modifiers: cmdKey | shiftKey,
                 action: .panelCancel, condition: .panelShown),
    CarbonHotKey(name: "cmd+shift+left", keyCode: leftKey, modifiers: cmdKey | shiftKey,
                 action: .panelStep(-1), condition: .panelShown),
    CarbonHotKey(name: "cmd+shift+right", keyCode: rightKey, modifiers: cmdKey | shiftKey,
                 action: .panelStep(1), condition: .panelShown),
]

private let machTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private struct TapStats {
    var keyDowns = 0
    var keyUps = 0
    var flagsChanges = 0
    // Written on the main thread by the Carbon handler.
    var carbonPresses = 0
    var lastEventNanoseconds: UInt64 = 0
    var slowCallbacks = 0
    var maxDelayNanoseconds: UInt64 = 0
    // Fixed at the first key event, so a synthetic event with a future
    // timestamp cannot change it.
    var timestampUnit: TimestampUnit?
}

// The unit of CGEvent.timestamp is not certain: mach ticks or nanoseconds.
private enum TimestampUnit {
    case machTicks, nanoseconds

    var name: String { self == .machTicks ? "mach ticks" : "nanoseconds" }

    func nanoseconds(_ raw: UInt64) -> UInt64 {
        self == .machTicks ? raw &* UInt64(machTimebase.numer) / UInt64(machTimebase.denom) : raw
    }
}

// The right unit gives the smallest delay that is not negative.
private func chooseUnit(raw: UInt64, now: UInt64) -> TimestampUnit? {
    let ticks = TimestampUnit.machTicks.nanoseconds(raw)
    switch (now >= ticks, now >= raw) {
    case (true, true): return now - ticks <= now - raw ? .machTicks : .nanoseconds
    case (true, false): return .machTicks
    case (false, true): return .nanoseconds
    case (false, false): return nil
    }
}

private func timed<T>(_ name: String, _ body: () -> T) -> T {
    let start = ContinuousClock.now
    let result = body()
    let elapsed = ContinuousClock.now - start
    if elapsed > .milliseconds(100) {
        hotKeyLogger.warning("\(name, privacy: .public) took \(elapsed.milliseconds) ms")
    }
    return result
}

private func processName(_ pid: pid_t) -> String {
    if let name = NSRunningApplication(processIdentifier: pid)?.localizedName { return name }
    var buffer = [CChar](repeating: 0, count: 256)
    return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : "unknown"
}

private func ownTapInformation() -> CGEventTapInformation? {
    var count: UInt32 = 0
    guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return nil }
    var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
    guard CGGetEventTapList(count, &list, &count) == .success else { return nil }
    return list.prefix(Int(count)).first { $0.tappingProcess == getpid() }
}

final class HotKey {
    private weak var switcher: Switcher?
    private weak var spaceMover: SpaceMover?
    private var tap: CFMachPort?
    private var engaged = false
    // Tap thread only, except the first value from init. A late Carbon Tab
    // press uses it to know if the Cmd hold already ended. Key events update
    // it, and resetAfterDisable() reads it again from the session, because
    // the tap gets no events while it is disabled.
    private var commandDown = false
    // Tap thread only. True from a commit that ends a hold until the next
    // Cmd press. A Carbon Tab press that comes after that commit is dropped,
    // or it would open and commit a second switch.
    private var holdCommitted = false
    // Key codes of the Option+H / L key downs that the tap stopped. The
    // frontmost application must not get a key up without its key down.
    // Read and written only on the tap thread.
    private var stoppedKeys: Set<Int64> = []
    // The tap thread adds 1 on each tick of a timer in its run loop. The
    // watchdog reads it to see if that run loop still runs.
    private let heartbeat = OSAllocatedUnfairLock(initialState: UInt64(0))
    // Read and written only on the main thread, in checkHealth().
    private var lastHeartbeat: UInt64 = 0
    private var stallReported = false
    private var watchdog: Timer?
    // Main thread only. Counts the ticks in which a reset block stays queued.
    private var pendingTicks = 0
    // The per-event path of the tap callback must not read UserDefaults or
    // query the session flags. Both can wait on cfprefsd or WindowServer, and
    // all keyboard input of the session waits for the callback. The main
    // thread updates the settings cache, and the tap thread reads it.
    private let switchSpaceEnabled = OSAllocatedUnfairLock(initialState: false)
    private let moveWindowEnabled = OSAllocatedUnfairLock(initialState: false)
    private var settingsObserver: NSObjectProtocol?
    // Set by the tap thread when it starts. The watchdog uses it to run the
    // reset on the tap thread.
    private let tapRunLoop = OSAllocatedUnfairLock<CFRunLoop?>(uncheckedState: nil)
    // True from the queueing of the watchdog reset until it runs.
    private let resetPending = OSAllocatedUnfairLock(initialState: false)
    // Written on the tap thread in record(...) and on the main thread in
    // carbonPressed(_:), read and reset on the diagnostics queue in
    // reportStatsIfDue(). One lock operation for each event keeps the
    // callback short.
    private let stats = OSAllocatedUnfairLock(initialState: TapStats())
    // The diagnostics queue only. The calls of the diagnostics go to
    // WindowServer and can wait. They must not run on the main thread, or the
    // main thread monitor would report a stall that they cause.
    private let diagnosticsQueue = DispatchQueue(label: "WindowSwitcher.Diagnostics", qos: .utility)
    private var diagnosticsTimer: DispatchSourceTimer?
    private var lastStatsReport = ContinuousClock.now
    private var lastStatsLog = ContinuousClock.now
    private var lastTapEnabled: Bool?
    private var lastSecureInput: (enabled: Bool, pid: pid_t)?
    private let mainThreadMonitor = MainThreadMonitor()
    // Main thread only.
    private var carbonHandler: EventHandlerRef?
    private var carbonRefs: [UInt32: EventHotKeyRef] = [:]
    // A failed registration is not tried again, so a rejected hot key gives
    // one log line and not one for each settings change.
    private var carbonFailed: Set<UInt32> = []
    // Follows engaged with a delay, because the tap thread sends each change
    // to the main thread.
    private var carbonPanelShown = false

    init?(switcher: Switcher, spaceMover: SpaceMover) {
        self.switcher = switcher
        self.spaceMover = spaceMover

        refreshSettings()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshSettings()
        }

        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let hotKey = Unmanaged<HotKey>.fromOpaque(refcon).takeUnretainedValue()
            let startNanoseconds = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            switch type {
            case .keyDown, .keyUp, .flagsChanged:
                let rawTimestamp = event.timestamp
                let result = hotKey.handle(type, event)
                hotKey.record(type, event, rawTimestamp: rawTimestamp,
                              startNanoseconds: startNanoseconds, endNanoseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
                return result
            default:
                return hotKey.handle(type, event)
            }
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        self.tap = tap

        // The tap is an active filter, so all keyboard input of the session
        // waits for the callback. AX calls on the main thread can block it for
        // up to 0.3 s each, so the tap uses its own run loop.
        // Cmd can be down at launch, and the tap gets no event for it.
        commandDown = CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let beat = heartbeat
        let runLoopBox = tapRunLoop
        let thread = Thread {
            runLoopBox.withLock { $0 = CFRunLoopGetCurrent() }
            let timer = Timer(timeInterval: heartbeatInterval, repeats: true) { _ in
                beat.withLock { $0 &+= 1 }
            }
            RunLoop.current.add(timer, forMode: .common)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "WindowSwitcher.HotKey"
        thread.qualityOfService = .userInteractive
        thread.start()

        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]
        let carbonCallback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == carbonSignature else { return OSStatus(eventNotHandledErr) }
            Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue().carbonPressed(id.id)
            return noErr
        }
        var handler: EventHandlerRef?
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), carbonCallback, types.count, &types,
                                                Unmanaged.passUnretained(self).toOpaque(), &handler)
        if handlerStatus == noErr {
            carbonHandler = handler
            updateCarbonHotKeys()
        } else {
            hotKeyLogger.error("cannot install the Carbon hotkey handler, OSStatus \(handlerStatus)")
        }

        // The system does not always send the disable event to the callback,
        // so the callback alone cannot keep the tap enabled.
        let timer = Timer(timeInterval: watchdogInterval, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        mainThreadMonitor.start()

        let diagnostics = DispatchSource.makeTimerSource(queue: diagnosticsQueue)
        diagnostics.schedule(deadline: .now() + 1, repeating: watchdogInterval)
        diagnostics.setEventHandler { [weak self] in
            self?.checkSecureInput()
            self?.reportStatsIfDue()
        }
        diagnostics.resume()
        diagnosticsTimer = diagnostics

        // Without the tap, a disabled Cmd+Tab would leave the user with no switcher.
        _ = CGSSetSymbolicHotKeyEnabled(1, false)
        _ = CGSSetSymbolicHotKeyEnabled(2, false)
    }

    deinit {
        watchdog?.invalidate()
        diagnosticsTimer?.cancel()
        if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
    }

    private func refreshSettings() {
        let defaults = UserDefaults.standard
        let switchSpace = defaults.bool(forKey: SettingsKey.switchSpace)
        let moveWindow = defaults.bool(forKey: SettingsKey.moveWindowToSpace)
        switchSpaceEnabled.withLock { $0 = switchSpace }
        moveWindowEnabled.withLock { $0 = moveWindow }
        updateCarbonHotKeys()
    }

    func restoreNativeHotKeys() {
        _ = CGSSetSymbolicHotKeyEnabled(1, true)
        _ = CGSSetSymbolicHotKeyEnabled(2, true)
        for ref in carbonRefs.values { _ = UnregisterEventHotKey(ref) }
        carbonRefs.removeAll()
        if let carbonHandler { _ = RemoveEventHandler(carbonHandler) }
        carbonHandler = nil
    }

    // Main thread only. Without the handler, nothing is registered. This
    // also stops a late panel state change after restoreNativeHotKeys().
    private func updateCarbonHotKeys() {
        guard carbonHandler != nil else { return }
        let switchSpace = switchSpaceEnabled.withLock { $0 }
        let moveWindow = moveWindowEnabled.withLock { $0 }
        for (index, hotKey) in carbonHotKeys.enumerated() {
            let id = UInt32(index + 1)
            let wanted: Bool
            switch hotKey.condition {
            case .always: wanted = true
            case .switchSpace: wanted = switchSpace
            case .moveWindow: wanted = moveWindow
            case .panelShown: wanted = carbonPanelShown
            }
            if let ref = carbonRefs[id] {
                if !wanted {
                    _ = UnregisterEventHotKey(ref)
                    carbonRefs[id] = nil
                }
            } else if wanted && !carbonFailed.contains(id) {
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(UInt32(hotKey.keyCode), UInt32(hotKey.modifiers),
                                                 EventHotKeyID(signature: carbonSignature, id: id),
                                                 GetApplicationEventTarget(), 0, &ref)
                if status == noErr, let ref {
                    carbonRefs[id] = ref
                } else {
                    carbonFailed.insert(id)
                    hotKeyLogger.error("cannot register the Carbon hotkey \(hotKey.name, privacy: .public), OSStatus \(status)")
                }
            }
        }
    }

    // Main thread only. engaged and stoppedKeys have one owner, the tap
    // thread, so the action runs there and needs no lock. The tap thread
    // already gets the watchdog reset in the same way.
    private func carbonPressed(_ id: UInt32) {
        stats.withLock { $0.carbonPresses += 1 }
        let index = Int(id) - 1
        guard carbonHotKeys.indices.contains(index), let runLoop = tapRunLoop.withLock({ $0 }) else { return }
        let action = carbonHotKeys[index].action
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
            _ = self?.perform(action, viaCarbon: true)
        }
        CFRunLoopWakeUp(runLoop)
    }

    // Tap thread only. Carbon calls must run on the main thread. async does
    // not wait, so the tap callback stays short.
    private func setEngaged(_ value: Bool) {
        guard engaged != value else { return }
        engaged = value
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.carbonPanelShown = value
            self.updateCarbonHotKeys()
        }
    }

    // Tap thread only. The result is false when the key must pass.
    private func perform(_ action: HotKeyAction, viaCarbon: Bool = false, isRepeat: Bool = false) -> Bool {
        guard let switcher else { return false }
        let suffix = viaCarbon ? " (Carbon)" : ""
        switch action {
        case .switcher(let previous):
            // A Carbon press comes through the main thread, which AX calls
            // can block. The tap can get the Cmd release first, and then no
            // later event would end the hold. The tap gets flagsChanged also
            // under Secure Event Input, so commandDown is the Cmd state of the
            // last key event before this press runs, not of the press itself.
            let held = !viaCarbon || commandDown
            if !held && holdCommitted {
                hotKeyLogger.notice("hotkey dropped: \(action.name, privacy: .public)\(suffix, privacy: .public), hold already committed")
                return true
            }
            setEngaged(held)
            defer {
                if !held {
                    holdCommitted = true
                    switcher.commit()
                }
            }
            if !isRepeat {
                hotKeyLogger.notice("hotkey matched: \(action.name, privacy: .public)\(suffix, privacy: .public)")
            }
            if previous { switcher.previous() } else { switcher.next() }
        case .switchSpace(let direction):
            guard !engaged, let spaceMover, switchSpaceEnabled.withLock({ $0 }) else { return false }
            hotKeyLogger.notice("hotkey matched: \(action.name, privacy: .public)\(suffix, privacy: .public)")
            _ = spaceMover.switchSpace(direction)
        case .moveWindow(let direction):
            guard !engaged, let spaceMover, moveWindowEnabled.withLock({ $0 }) else { return false }
            hotKeyLogger.notice("hotkey matched: \(action.name, privacy: .public)\(suffix, privacy: .public)")
            _ = spaceMover.moveWindow(direction)
        case .panelCancel:
            guard engaged else { return false }
            if viaCarbon { hotKeyLogger.notice("hotkey matched: \(action.name, privacy: .public)\(suffix, privacy: .public)") }
            setEngaged(false)
            switcher.cancel()
        case .panelStep(let delta):
            guard engaged else { return false }
            if viaCarbon { hotKeyLogger.notice("hotkey matched: \(action.name, privacy: .public)\(suffix, privacy: .public)") }
            switcher.step(by: delta)
        }
        return true
    }

    // Tap thread only. The three counts and the delay tell if the system
    // delivers keys to the tap, and how late. Events that SpaceMover posts are
    // not counted, because they do not come from the keyboard.
    private func record(_ type: CGEventType, _ event: CGEvent, rawTimestamp: UInt64,
                        startNanoseconds: UInt64, endNanoseconds: UInt64) {
        if event.getIntegerValueField(.eventSourceUserData) == spaceMoverEventMarker { return }
        let loggedUnit = stats.withLock { stats -> TimestampUnit? in
            switch type {
            case .keyDown: stats.keyDowns += 1
            case .keyUp: stats.keyUps += 1
            default: stats.flagsChanges += 1
            }
            stats.lastEventNanoseconds = endNanoseconds
            var first: TimestampUnit?
            if rawTimestamp != 0 {
                if stats.timestampUnit == nil, let unit = chooseUnit(raw: rawTimestamp, now: startNanoseconds) {
                    stats.timestampUnit = unit
                    first = unit
                }
                if let unit = stats.timestampUnit {
                    let delay = elapsedNanoseconds(since: unit.nanoseconds(rawTimestamp), now: startNanoseconds)
                    stats.maxDelayNanoseconds = max(stats.maxDelayNanoseconds, delay)
                }
            }
            if elapsedNanoseconds(since: startNanoseconds, now: endNanoseconds) > slowCallbackNanoseconds {
                stats.slowCallbacks += 1
            }
            return first
        }
        if let loggedUnit {
            hotKeyLogger.notice("first event timestamp: raw \(rawTimestamp), mach_absolute_time \(mach_absolute_time()), uptime \(startNanoseconds) ns, unit \(loggedUnit.name, privacy: .public)")
        }
    }

    // Diagnostics queue only. One line for each period. The line shows if the
    // tap got the keys (counts), if they came late (delay and tap latency), and
    // if the system saw keys that the tap did not (system key down time).
    private func reportStatsIfDue() {
        let now = ContinuousClock.now
        guard now - lastStatsReport >= statsInterval else { return }
        lastStatsReport = now
        let snapshot = stats.withLock { stats -> TapStats in
            let copy = stats
            stats.keyDowns = 0
            stats.keyUps = 0
            stats.flagsChanges = 0
            stats.carbonPresses = 0
            stats.slowCallbacks = 0
            stats.maxDelayNanoseconds = 0
            return copy
        }
        let systemSeconds = timed("secondsSinceLastEventType") {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        }
        // CGGetEventTapList resets the latency counters of every tap that it
        // lists. So the latency here covers the time since the last report,
        // and an external read of the list does not show the long-term maximum.
        let information = timed("CGGetEventTapList") { ownTapInformation() }
        let enabled = information?.enabled
        let latencyLimit: Float = 100_000
        let changed = enabled != lastTapEnabled || (information?.maxUsecLatency ?? 0) > latencyLimit
        lastTapEnabled = enabled
        let received = snapshot.keyDowns + snapshot.keyUps + snapshot.flagsChanges + snapshot.carbonPresses
        let quiet = received == 0 && snapshot.slowCallbacks == 0 && systemSeconds > 30 && !changed
        if quiet && now - lastStatsLog < statsMaxSilence { return }
        lastStatsLog = now
        let nowNanoseconds = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let sinceLast = snapshot.lastEventNanoseconds == 0
            ? "no event yet"
            : "\(elapsedNanoseconds(since: snapshot.lastEventNanoseconds, now: nowNanoseconds) / 1_000_000) ms ago"
        let tapText = information.map {
            "enabled \($0.enabled), tap latency since the last report avg \(clampedInt(Double($0.avgUsecLatency))) us, max \(clampedInt(Double($0.maxUsecLatency))) us"
        } ?? "not in the tap list"
        let line = "tap stats: keyDown \(snapshot.keyDowns), keyUp \(snapshot.keyUps), flagsChanged \(snapshot.flagsChanges), "
            + "last tap event \(sinceLast), last system key down \(clampedInt(systemSeconds * 1000)) ms ago, "
            + "\(tapText), slow callbacks \(snapshot.slowCallbacks), max event delay \(snapshot.maxDelayNanoseconds / 1_000_000) ms, "
            + "carbon pressed \(snapshot.carbonPresses)"
        hotKeyLogger.notice("\(line, privacy: .public)")
    }

    // Diagnostics queue only. While another process holds Secure Event Input,
    // the system may not deliver key events to a tap.
    private func checkSecureInput() {
        let enabled = timed("IsSecureEventInputEnabled") { IsSecureEventInputEnabled() }
        var pid: pid_t = 0
        if enabled, let session = timed("CGSessionCopyCurrentDictionary", { CGSessionCopyCurrentDictionary() }) as? [String: Any],
           let holder = session["kCGSSessionSecureInputPID"] as? NSNumber {
            pid = holder.int32Value
        }
        if let last = lastSecureInput, last.enabled == enabled, last.pid == pid { return }
        lastSecureInput = (enabled, pid)
        if !enabled {
            hotKeyLogger.notice("secure event input is disabled")
        } else if pid == 0 {
            hotKeyLogger.notice("secure event input is enabled, holder unknown")
        } else {
            hotKeyLogger.notice("secure event input is enabled, holder pid \(pid) \(processName(pid), privacy: .public)")
        }
    }

    // Main thread only. A stall is reported once, and not on each tick.
    private func checkHealth() {
        if let tap, !CGEvent.tapIsEnabled(tap: tap) {
            // The tap thread owns engaged and stoppedKeys, so it runs the
            // reset. The tap is disabled until then, so the reset cannot
            // clear a key that the tap swallowed after the enable.
            if let runLoop = tapRunLoop.withLock({ $0 }) {
                let queued = resetPending.withLock { pending -> Bool in
                    if pending { return false }
                    pending = true
                    return true
                }
                if queued {
                    pendingTicks = 0
                    hotKeyLogger.error("watchdog found the event tap disabled, and queued a reset and an enable on the tap thread")
                    CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { [weak self] in
                        guard let self else { return }
                        self.resetAfterDisable()
                        CGEvent.tapEnable(tap: tap, enable: true)
                        self.resetPending.withLock { $0 = false }
                    }
                    CFRunLoopWakeUp(runLoop)
                } else {
                    pendingTicks += 1
                    // The tap thread did not run the block. Keys stay lost
                    // while the tap is disabled, so the main thread enables it.
                    // The queued block stays queued, so resetAfterDisable()
                    // still corrects commandDown on the tap thread. Carbon
                    // presses queued later run after it.
                    if pendingTicks >= pendingTicksLimit {
                        hotKeyLogger.error("the queued reset did not run in \(self.pendingTicks) ticks, and the watchdog enabled the event tap on the main thread")
                        CGEvent.tapEnable(tap: tap, enable: true)
                        pendingTicks = 0
                    }
                }
            } else {
                hotKeyLogger.error("watchdog found the event tap disabled, and enabled it on the main thread")
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        } else {
            pendingTicks = 0
        }
        let beat = heartbeat.withLock { $0 }
        if beat == lastHeartbeat {
            if !stallReported {
                stallReported = true
                hotKeyLogger.fault("the run loop of the event tap thread does not respond")
            }
        } else {
            if stallReported {
                hotKeyLogger.notice("the run loop of the event tap thread responds again")
            }
            stallReported = false
            lastHeartbeat = beat
        }
    }

    // Tap thread only.
    private func resetAfterDisable() {
        // A key up that occurs while the tap is disabled does not come
        // later. A stale key code would stop the key up of a later key press.
        stoppedKeys.removeAll()
        // The tap does not get the Cmd release if it occurs while the tap is
        // disabled, so the current flags tell if Cmd is still down. This
        // query runs only after a disable, so the WindowServer round trip is
        // acceptable here. The key down check in handle(_:_:) is a second guard.
        setCommandDown(CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand))
        if engaged && !commandDown {
            endHold()
        }
    }

    // Tap thread only.
    private func setCommandDown(_ down: Bool) {
        commandDown = down
        if down { holdCommitted = false }
    }

    // Tap thread only.
    private func endHold() {
        setEngaged(false)
        holdCommitted = true
        switcher?.commit()
    }

    // All keyboard input of the session waits until this function returns.
    // The Switcher methods only add work to the Switcher queue, and the
    // SpaceMover methods only take a lock and add work to the SpaceMover
    // queue, so it returns fast. Switcher state is not read here, because it
    // is changed on the Switcher queue.
    // engaged is read and written only on the tap thread.
    // It is true from Cmd+Tab until the Cmd release or Esc.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        guard switcher != nil else { return pass }

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            hotKeyLogger.error("event tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)")
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                hotKeyLogger.notice("event tap enabled again")
            }
            resetAfterDisable()
            return pass

        case .flagsChanged:
            setCommandDown(event.flags.contains(.maskCommand))
            if engaged && !commandDown {
                endHold()
            }
            return pass

        case .keyDown:
            // The Ctrl+Left / Right arrow events that SpaceMover posts must go
            // to the system. With the panel open, the arrow keys move the selection.
            if event.getIntegerValueField(.eventSourceUserData) == spaceMoverEventMarker { return pass }
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            setCommandDown(flags.contains(.maskCommand))
            if engaged && !commandDown {
                endHold()
            }
            // A key down that the tap passes also has a key up that it must pass.
            let wasStopped = stoppedKeys.remove(keyCode) != nil
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let isSpaceKey = !engaged && (keyCode == hKey || keyCode == lKey)
                && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl)
            // A repeat follows its first key down, also when the modifiers or
            // the settings changed during the hold. A key up without a key
            // down, or a key down that types a character, would reach the
            // application otherwise.
            if wasStopped && isRepeat {
                stoppedKeys.insert(keyCode)
                if isSpaceKey, !flags.contains(.maskShift),
                   switchSpaceEnabled.withLock({ $0 }), let spaceMover {
                    _ = spaceMover.switchSpace(keyCode == hKey ? .left : .right, isRepeat: true)
                }
                return nil
            }
            if isSpaceKey, spaceMover != nil {
                let direction: SpaceDirection = keyCode == hKey ? .left : .right
                // The first key down of this hold was passed, so its repeats pass.
                if isRepeat { return pass }
                // A dropped request is logged by the mover. The key is still
                // stopped, because Option+H and Option+L type characters in a
                // text field.
                let action: HotKeyAction = flags.contains(.maskShift) ? .moveWindow(direction) : .switchSpace(direction)
                guard perform(action) else { return pass }
                stoppedKeys.insert(keyCode)
                return nil
            }
            if keyCode == tabKey && flags.contains(.maskCommand)
                && !flags.contains(.maskControl) && !flags.contains(.maskAlternate) {
                _ = perform(.switcher(previous: flags.contains(.maskShift)), isRepeat: isRepeat)
                return nil
            }
            guard engaged else { return pass }
            switch keyCode {
            case escapeKey: _ = perform(.panelCancel)
            case leftKey: _ = perform(.panelStep(-1))
            case rightKey: _ = perform(.panelStep(1))
            default: break
            }
            // Cmd is down while engaged. Other keys would go to the frontmost
            // application as shortcuts such as Cmd+W.
            return nil

        case .keyUp:
            if event.getIntegerValueField(.eventSourceUserData) == spaceMoverEventMarker { return pass }
            // The key up has no Option flag when the user releases Option
            // first, so only the key code is compared.
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            return stoppedKeys.remove(keyCode) != nil ? nil : pass

        default:
            return pass
        }
    }
}
