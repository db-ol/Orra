import AppKit
import CoreGraphics

/// Owns the event tap that watches the keyboard for a hold of a talk key.
///
/// This is an active tap at the session level, so it can
/// swallow fn's own events. The system only creates it once Orra has
/// Accessibility access. The tap sees key down, key up and flags changed events and
/// never stores or logs which key was pressed. Key ups matter for a combination with a
/// regular key, such as Command, Shift and D.
///
/// The tap runs on the main run loop, so every key press on the Mac waits for
/// the main thread. Never block the main thread while the tap is installed.
///
/// Revoking Accessibility access while an active tap is installed can freeze
/// keyboard and mouse input on recent macOS versions (Apple Developer Forums
/// thread 844416). PushToTalkController removes the tap when it learns that
/// access is gone. A tap the system switched off is never switched back on,
/// see `handle(type:keyCode:flags:)`.
///
/// Mouse clicks do not go through the tap, so they never wait for Orra. While the tap is
/// installed, a global NSEvent monitor observes mouse button presses instead. It cannot
/// delay or change them, and for mouse events it needs no permission.
///
/// The detector has no clock. The tap passes the time each event arrived, and runs the
/// one timer the detector asks for at a time, for the delay of a left hand key or the
/// translation key, or for a tap's double press window, as a task on the main actor that
/// never blocks. The time of a key down is read in the tap's callback, before anything
/// else, so the timing log measures from there.
///
/// While the user records a talk key by pressing it, see `chooseKey`, the tap reports
/// key events instead of detecting holds, but only while Orra is the active app.
final class HotkeyTap {
    /// Creates the event tap and the click monitor for a HotkeyTap and switches them on.
    /// Returns what removes both again, or nil when the system refuses the tap, which
    /// means Orra does not have Accessibility access. A closure, so tests never install a
    /// real tap. The app uses `installLive`.
    typealias Install = @MainActor (HotkeyTap) -> Remove?
    /// Removes an installed tap. True when the system has already switched it off, so it
    /// does not need switching off again.
    typealias Remove = @MainActor (_ systemSwitchedOff: Bool) -> Void

    /// Waits for a timer. Tests pass one that never returns and fire timers themselves.
    typealias Wait = @MainActor (Duration) async -> Void

    private let install: Install
    private let onEvent: (PushToTalkStateMachine.Event) -> Void
    private let onSwitchedOff: (CGEventType) -> Void
    private let wait: Wait
    private let isAppActive: @MainActor () -> Bool
    private var detector: TalkKeyDetector
    /// Removes the installed tap. Nil while no tap is installed.
    private var removeInstalled: Remove?
    /// The running timer and the detector generation it was started for.
    private var timerTask: Task<Void, Never>?
    private var timerGeneration: Int?
    /// Receives one key down or flags changed event while the user records a talk key.
    typealias Chooser = (_ type: CGEventType, _ keyCode: Int64, _ flags: CGEventFlags) -> Void
    /// Receives the events while the user records a talk key. Nil otherwise.
    private var chooser: Chooser?

    /// - Parameters:
    ///   - keys: The keys that start a dictation.
    ///   - delayedKeys: The keys among them whose press counts only after a wait, as the
    ///     left hand keys do, see `TalkKeyDetector.delayedKeys`.
    ///   - modes: How each key starts a dictation. A key missing here holds.
    ///   - install: Creates the tap, see `Install`.
    ///   - onEvent: Receives the push to talk events.
    ///   - onSwitchedOff: Called after the system switched the tap off and the tap removed
    ///     itself, with the reason the system gave.
    ///   - handsFree: Whether a double press starts a hands free dictation.
    ///   - wait: Waits for a timer, see `Wait`.
    ///   - isAppActive: Whether Orra is the active app, so a key the user presses to
    ///     choose a talk key is meant for Orra.
    init(
        keys: Set<Hotkey>,
        delayedKeys: Set<Hotkey> = [],
        modes: [Hotkey: TriggerMode] = [:],
        handsFree: Bool = true,
        install: @escaping Install,
        wait: @escaping Wait = { try? await Task.sleep(for: $0) },
        isAppActive: @escaping @MainActor () -> Bool = { NSApplication.shared.isActive },
        onEvent: @escaping (PushToTalkStateMachine.Event) -> Void,
        onSwitchedOff: @escaping (CGEventType) -> Void = { _ in }
    ) {
        detector = TalkKeyDetector(keys: keys, delayedKeys: delayedKeys, modes: modes, handsFreeEnabled: handsFree)
        self.install = install
        self.wait = wait
        self.isAppActive = isAppActive
        self.onEvent = onEvent
        self.onSwitchedOff = onSwitchedOff
    }

    /// Switches to other talk keys at once, to the keys among them whose press counts only
    /// after a wait, see `TalkKeyDetector.delayedKeys`, and to their modes. Ends a hold or a
    /// hands free dictation of a key that is no longer one.
    func setKeys(_ keys: Set<Hotkey>, delayedKeys: Set<Hotkey> = [], modes: [Hotkey: TriggerMode] = [:]) {
        let event = detector.setKeys(keys, delayedKeys: delayedKeys, modes: modes)
        afterDetectorChange(event)
    }

    /// Turns double press for hands free on or off.
    func setHandsFree(_ on: Bool) {
        let event = detector.setHandsFreeEnabled(on)
        afterDetectorChange(event)
    }

    /// The owner tells that no hands free dictation runs, see
    /// `TalkKeyDetector.endHandsFree()`.
    func endHandsFree() {
        detector.endHandsFree()
        updateTimer()
    }

    /// The owner tells that the recording limit stopped the current dictation. True when
    /// the next press of its key only sends `.pressedAfterLimit`, see
    /// `TalkKeyDetector.stopAtLimit()`.
    func stopAtLimit() -> Bool {
        let waits = detector.stopAtLimit()
        updateTimer()
        return waits
    }

    /// The owner ends the wait for that press, see `TalkKeyDetector.endLimitWindow()`.
    func endLimitWindow() {
        detector.endLimitWindow()
        updateTimer()
    }

    /// Whether the press that is to finish the hands free dictation in progress is down,
    /// see `TalkKeyDetector.finishingKeyIsDown`.
    var finishingKeyIsDown: Bool {
        detector.finishingKeyIsDown
    }

    /// The talk key the current press or dictation is about, if any.
    var activeKey: Hotkey? {
        detector.phase.key
    }

    /// When the key of the current press or dictation went down, as the tap saw it, and
    /// whether the press waited before it counted. For the timing log.
    var press: (keyDown: ContinuousClock.Instant, waited: Bool)? {
        guard detector.phase.key != nil, let pressedAt = detector.pressedAt else { return nil }
        return (pressedAt, detector.pressWaited)
    }

    /// While `chooser` is set and Orra is the active app, every key down and flags changed
    /// event goes to it instead of starting a hold. fn's events are swallowed, so the
    /// "Press fn key to" action does not fire, and so are key downs, so a key pressed to
    /// record types nothing and Escape does not close the window. The events of the other
    /// modifiers pass through, so apps keep an accurate picture of which are down.
    /// Setting it ends a hold in progress. Nil ends the recording.
    func chooseKey(_ chooser: Chooser?) {
        self.chooser = chooser
        if chooser != nil {
            afterDetectorChange(detector.reset())
        }
    }

    /// Sends the event, if any, and starts or stops the timer the detector asks for.
    private func afterDetectorChange(_ event: PushToTalkStateMachine.Event?) {
        if let event {
            onEvent(event)
        }
        updateTimer()
    }

    private func updateTimer() {
        guard let timer = detector.timer else {
            timerTask?.cancel()
            timerTask = nil
            timerGeneration = nil
            return
        }
        let generation = detector.generation
        guard timerGeneration != generation else { return }
        timerTask?.cancel()
        timerGeneration = generation
        timerTask = Task { [weak self, wait] in
            await wait(timer.duration)
            guard !Task.isCancelled else { return }
            self?.fireTimer(generation: generation)
        }
    }

    /// The timer started for `generation` fired. Internal so tests can fire it.
    func fireTimer(generation: Int? = nil) {
        guard let generation = generation ?? timerGeneration else { return }
        if timerGeneration == generation {
            timerTask = nil
            timerGeneration = nil
        }
        afterDetectorChange(detector.timerFired(generation: generation))
    }

    var isInstalled: Bool { removeInstalled != nil }

    /// Creates and enables the tap. Returns false when the system refuses, which
    /// means Orra does not have Accessibility access.
    func start() -> Bool {
        if isInstalled { return true }
        guard let remove = install(self) else {
            return false
        }
        removeInstalled = remove
        return true
    }

    /// A mouse button went down. Ends a hold of a key that modifies clicks, such as right
    /// Control, whose click opens a context menu. Internal so tests can call it.
    func clickDuringHold() {
        afterDetectorChange(detector.cancelForClick())
    }

    /// Disables and removes the tap. Ends a hold in progress.
    /// - Parameter systemSwitchedOff: True when the system has already switched the tap
    ///   off, so it is only removed.
    func stop(systemSwitchedOff: Bool = false) {
        guard let removeInstalled else { return }
        self.removeInstalled = nil
        removeInstalled(systemSwitchedOff)
        afterDetectorChange(detector.reset())
    }

    /// Handles one event from the tap. Returns true to swallow it. Internal so tests can
    /// feed it events without a tap.
    func handle(type: CGEventType, keyCode: Int64, flags: CGEventFlags, at now: ContinuousClock.Instant = .now) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The system switched the tap off and events were missed, possibly the
            // release of a hold, so start over. The system is reported to do this again
            // and again once Accessibility access is gone, while AXIsProcessTrusted can
            // still answer yes from its cache. So the tap never switches itself back on.
            // It removes itself, and the owner installs a new tap later, which the system
            // refuses without access.
            stop(systemSwitchedOff: true)
            onSwitchedOff(type)
            return false
        default:
            if let chooser, isAppActive() {
                // A key is chosen at its release, so the detector never sees half a press.
                chooser(type, keyCode, flags)
                return type == .keyDown || (type == .flagsChanged && keyCode == TalkKey.fn.keyCode)
            }
            let decision = detector.handle(type: type, keyCode: keyCode, flags: flags, at: now)
            afterDetectorChange(decision.event)
            return decision.swallow
        }
    }

    /// The real tap: an active tap at the session level for key down, key up and flags
    /// changed events on the main run loop, and the click monitor.
    static func installLive(_ tap: HotkeyTap) -> Remove? {
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
            | CGEventMask(1) << CGEventType.keyUp.rawValue
            | CGEventMask(1) << CGEventType.flagsChanged.rawValue
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hotkeyTapCallback,
            userInfo: Unmanaged.passUnretained(tap).toOpaque()
        ) else {
            return nil
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        let clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { @Sendable [weak tap] _ in
            Task { @MainActor in
                tap?.clickDuringHold()
            }
        }
        return { systemSwitchedOff in
            // Switching a tap off waits for the WindowServer's reply on the main thread.
            // A tap the system switched off needs no second call, which matters because
            // the system does that when it finds the main thread slow. Releasing the tap
            // still makes one such call.
            if !systemSwitchedOff {
                CGEvent.tapEnable(tap: port, enable: false)
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(port)
            if let clickMonitor {
                NSEvent.removeMonitor(clickMonitor)
            }
        }
    }
}

/// The C callback for the tap. It cannot capture context, so the `HotkeyTap`
/// arrives through `userInfo`. The tap's run loop source is on the main run
/// loop, so this runs on the main thread, which `assumeIsolated` checks.
nonisolated private func hotkeyTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    // First, so a key down is timed as early as Orra can see it.
    let now = ContinuousClock.now
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let tap = Unmanaged<HotkeyTap>.fromOpaque(userInfo).takeUnretainedValue()
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let flags = event.flags
    let swallow = MainActor.assumeIsolated {
        tap.handle(type: type, keyCode: keyCode, flags: flags, at: now)
    }
    return swallow ? nil : Unmanaged.passUnretained(event)
}
