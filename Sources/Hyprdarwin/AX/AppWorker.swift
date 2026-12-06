// Event-driven discovery through one AXObserver per app, the window-level
// subscriptions, the admitted subroles and the AXEnhancedUserInterface
// workaround follow HyprMac (https://github.com/zacharytgray/HyprMac,
// HyprMac/Core/Discovery/AXNotificationService.swift and
// HyprMac/Models/HyprWindow.swift, MIT License, Copyright (c) 2026 Zachary Gray).
// Running each app's AX work on its own thread is AeroSpace's approach.
// See THIRD_PARTY_NOTICES.md.

import AppKit
import ApplicationServices
import HyprdarwinCore

enum WorkerEvent {
    /// Every manageable window the app lists right now, and the ones it
    /// has on another Space (another desktop, or native fullscreen).
    /// `departing` are those of `away` on no Space, in their close grace.
    case windows(pid: pid_t, [WindowInfo], away: Set<WindowID>, departing: Set<WindowID>, initial: Bool)
    case destroyed(pid: pid_t, WindowID)
    case frame(WindowID, CGRect)
    case title(WindowID, String)
    case focused(pid: pid_t, WindowID?)
    /// Frames read back after a write batch.
    case applied([WindowID: CGRect])
}

/// All Accessibility work for one app. The app's AXObserver lives on this
/// worker's own thread and run loop, and every AX call into the app runs
/// there too, so an app that hangs stalls only its worker, never the main
/// thread or the keyboard. Events go to `sink` on the main thread.
final class AppWorker {
    let pid: pid_t
    let bundleID: String
    let appName: String

    private let initial: Bool
    private let sink: (WorkerEvent) -> Void
    private var runLoop: CFRunLoop?

    // worker-thread state
    private let appElement: AXUIElement
    private var observer: AXObserver?
    private var elements: [WindowID: AXUIElement] = [:]
    private var subscribed: Set<WindowID> = []
    private var reconcileTimer: CFRunLoopTimer?
    private var sentFirstSnapshot = false
    /// The app was still launching when its worker started.
    private let launchingAtStart: Bool
    /// Not answering yet (no observer, no window list, or a window it does
    /// not describe): when to ask again.
    private var readiness = ReadinessRetry()
    private var retryPending = false
    /// The current run of failures includes a refused observer or window
    /// list (not only a window mid-transition): worth an info line.
    private var notableFailure = false
    /// Re-list requests from outside (the listing probe, refreshAll and others) before the first list.
    private var relistRequestsBeforeFirstList = 0
    private var launchFinish = LaunchFinish()
    private var hidden = false
    private var departures = DepartureTracker()

    static let admittedSubroles: Set<String> = [
        "", kAXStandardWindowSubrole as String, kAXDialogSubrole as String,
        kAXSystemDialogSubrole as String, kAXFloatingWindowSubrole as String,
    ]

    private static let appNotifications = [
        kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
    ]
    private static let windowNotifications = [
        kAXUIElementDestroyedNotification, kAXMovedNotification, kAXResizedNotification,
        kAXTitleChangedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
    ]

    init(app: NSRunningApplication, initial: Bool, sink: @escaping (WorkerEvent) -> Void) {
        pid = app.processIdentifier
        bundleID = app.bundleIdentifier ?? ""
        appName = app.localizedName ?? bundleID
        hidden = app.isHidden
        launchingAtStart = !app.isFinishedLaunching
        self.initial = initial
        self.sink = sink
        appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)
    }

    func start() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 10, 10, 0, 0) { [weak self] _ in
                self?.reattachAndList()
            }
            reconcileTimer = timer
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
            ready.signal()
            attach()
            snapshot()
            CFRunLoopRun()
        }
        thread.name = "hyprdarwin.ax.\(appName)"
        thread.qualityOfService = .userInitiated
        thread.start()
        ready.wait()
    }

    func stop() {
        perform { [self] in
            if let reconcileTimer { CFRunLoopTimerInvalidate(reconcileTimer) }
            if let observer {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
            }
            observer = nil
            elements.removeAll()
            CFRunLoopStop(CFRunLoopGetCurrent())
        }
    }

    private func perform(_ block: @escaping () -> Void) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    private func send(_ event: WorkerEvent) {
        DispatchQueue.main.async { [sink] in sink(event) }
    }

    // MARK: - Requests from the main thread

    func refresh() {
        perform { [self] in
            if !sentFirstSnapshot { relistRequestsBeforeFirstList += 1 }
            snapshot()
        }
    }

    /// The app finished launching: it answers Accessibility now, so attach
    /// the observer if it refused before and list its windows, instead of
    /// waiting for the next retry.
    func appFinishedLaunching() {
        perform { [self] in
            guard launchFinish.signal() else { return }
            Log.debug("\(appName) (\(pid)) finished launching, \(Log.sinceStart)")
            reattachAndList()
        }
    }

    /// Re-list after `delay` (worker thread).
    private func snapshot(after delay: CFTimeInterval) {
        let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0) { [weak self] _ in
            self?.snapshot()
        }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
    }

    func setHidden(_ isHidden: Bool) {
        perform { [self] in
            hidden = isHidden
            reattachAndList()
        }
    }

    /// Write frames. `positionOnly` entries keep their size (parking).
    /// `completion` runs on the worker thread once the batch is written.
    func setFrames(_ items: [(id: WindowID, frame: CGRect, positionOnly: Bool)], completion: (() -> Void)? = nil) {
        perform { [self] in
            defer { completion?() }
            // EnhancedUI makes apps animate and fight AX writes; switch it off
            // around the batch (yabai, AeroSpace and HyprMac do the same)
            let enhanced = boolAttribute(appElement, "AXEnhancedUserInterface") == true
            if enhanced { AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
            var results: [WindowID: CGRect] = [:]
            for item in items {
                guard let element = elements[item.id] else { continue }
                if item.positionOnly {
                    setPosition(element, item.frame.origin)
                } else {
                    // size, move, size again: macOS clamps a resize to the
                    // screen the window is on, so the first one may be cut short
                    setSize(element, item.frame.size)
                    setPosition(element, item.frame.origin)
                    if let size = readSize(element), abs(size.width - item.frame.width) > 1 || abs(size.height - item.frame.height) > 1 {
                        setSize(element, item.frame.size)
                    }
                }
                if let frame = readFrame(element) { results[item.id] = frame }
            }
            if enhanced { AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) }
            send(.applied(results))
        }
    }

    /// Raise and focus `id` inside its app (the caller fronts the process).
    func raise(_ id: WindowID) {
        perform { [self] in
            guard let element = elements[id] else { return }
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
    }

    /// Bring `id` to the front without focusing it (floating_on_top). A
    /// minimized window stays in the Dock and a hidden app stays hidden.
    /// `completion` runs on the worker thread once the app has answered.
    func raiseWithoutFocus(_ id: WindowID, completion: @escaping () -> Void) {
        perform { [self] in
            defer { completion() }
            guard !hidden, let element = elements[id], boolAttribute(element, kAXMinimizedAttribute) != true else { return }
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        }
    }

    /// Run `block` on the worker thread once everything already asked of
    /// this app is done.
    func afterPending(_ block: @escaping () -> Void) { perform(block) }

    func close(_ id: WindowID) {
        perform { [self] in
            guard let element = elements[id] else { return }
            var button: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button) == .success,
               let button, CFGetTypeID(button) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            }
        }
    }

    func reportFocus() { perform { [self] in sendFocus() } }

    // MARK: - Worker thread

    private func attach() {
        var created: AXObserver?
        let error = AXObserverCreate(pid, axObserverCallback, &created)
        guard error == .success, let created else {
            notAnswering("observer: \(Self.describe(error))", notable: true)
            return
        }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var attached = false
        var refusal = AXError.success
        for name in Self.appNotifications {
            let result = AXObserverAddNotification(created, appElement, name as CFString, refcon)
            if result == .success || result == .notificationAlreadyRegistered {
                attached = true
            } else {
                refusal = result
            }
        }
        guard attached else {
            // a freshly launched app may not answer yet
            notAnswering("notifications: \(Self.describe(refusal))", notable: true)
            return
        }
        observer = created
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(created), .defaultMode)
        for (id, element) in elements { subscribe(element, id) }
    }

    private func reattachAndList() {
        if observer == nil { attach() }
        snapshot()
    }

    /// The app did not answer: ask again soon (ReadinessRetry), so its
    /// windows are tiled as soon as it does. At most one retry is pending.
    private func notAnswering(_ reason: String, notable: Bool) {
        guard !retryPending else { return }
        if notable { notableFailure = true }
        let first = !readiness.isFailing
        switch readiness.failed(now: Date()) {
        case .retry(let delay):
            if first {
                let launching = launchingAtStart ? " (it was still launching when hyprdarwin attached)" : ""
                log(notableFailure, "AX for \(appName) (\(pid)) is not answering yet at \(Log.sinceStart)\(launching): \(reason); asking again every \(delay) s")
            }
            retryPending = true
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0) { [weak self] _ in
                guard let self else { return }
                self.retryPending = false
                self.reattachAndList()
            }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, .defaultMode)
        case .gaveUp:
            log(notableFailure, "AX for \(appName) (\(pid)) still not answering after \(Int(ReadinessRetry.giveUpAfter)) s (\(reason)); the 10 s re-list still covers it")
        case .exhausted:
            break
        }
    }

    /// Observer attached and every listed window described.
    private func answering() {
        if let streak = readiness.answered(now: Date()) {
            log(notableFailure, "AX for \(appName) (\(pid)) answered at \(Log.sinceStart), after \(streak.retries) retries over \(String(format: "%.2f", streak.waited)) s")
        }
        notableFailure = false
    }

    private func log(_ notable: Bool, _ message: @autoclosure () -> String) {
        if notable { Log.info(message()) } else { Log.debug(message()) }
    }

    private static func describe(_ error: AXError) -> String {
        switch error {
        case .cannotComplete: "cannot complete"
        case .apiDisabled: "Accessibility disabled"
        case .notImplemented: "not implemented"
        case .invalidUIElement: "invalid element"
        case .failure: "failure"
        default: "AX error \(error.rawValue)"
        }
    }

    private func subscribe(_ element: AXUIElement, _ id: WindowID) {
        guard let observer, !subscribed.contains(id) else { return }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let destroyed = AXObserverAddNotification(observer, element, kAXUIElementDestroyedNotification as CFString, refcon)
        for name in Self.windowNotifications.dropFirst() {
            AXObserverAddNotification(observer, element, name as CFString, refcon)
        }
        // without the destroy notification the close would go unnoticed; retry next snapshot
        if destroyed == .success || destroyed == .notificationAlreadyRegistered { subscribed.insert(id) }
    }

    private func snapshot() {
        if hidden {
            send(.windows(pid: pid, [], away: [], departing: [], initial: initial && !sentFirstSnapshot))
            sentFirstSnapshot = true
            if observer != nil { answering() }
            return
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
        let list: [AXUIElement]
        switch error {
        case .success:
            list = (value as? [AXUIElement]) ?? []
        case .noValue, .attributeUnsupported:
            list = []
        default:
            // busy or not ready: a failed read must not look like "no windows"
            notAnswering("window list: \(Self.describe(error))", notable: true)
            return
        }
        var infos: [WindowInfo] = []
        var away: Set<WindowID> = []
        var departing: Set<WindowID> = []
        var present: Set<WindowID> = []
        var unreadable = 0
        for element in list {
            guard let id = windowID(of: element) else { continue }
            present.insert(id)
            AXUIElementSetMessagingTimeout(element, 1.0)
            elements[id] = element
            subscribe(element, id)
            departures.forget(id)
            // native fullscreen windows live in their own Space; leave them
            // alone, in their place for when they come back
            if boolAttribute(element, "AXFullScreen") == true {
                away.insert(id)
                continue
            }
            switch readInfo(element, id: id) {
            case .window(let info):
                infos.append(info)
            case .unsure:
                // mid-transition (into or out of fullscreen) or busy: keep its place
                Log.debug("window \(id) of \(appName) is listed but unreadable for now: keeping its place")
                away.insert(id)
                unreadable += 1
            case .unmanageable:
                break
            }
        }
        // apps list only the current Space's windows. One no longer listed
        // but still on a Space (or still on screen) is on another one or on
        // its way there; keep its element so its destroyed notification
        // still counts. One that stays on no Space is closed.
        let now = Date()
        for id in elements.keys where !present.contains(id) {
            switch departures.verdict(for: id, onASpace: SkyLight.isOnASpace(id) == true, onScreen: WindowStack.isOnScreen(id), now: now) {
            case .away:
                away.insert(id)
            case .closing(let recheckAfter):
                if recheckAfter == DepartureTracker.closeGrace {
                    Log.info("window \(id) of \(appName) left its app's list and every Space: closed unless it is back within \(recheckAfter) s")
                }
                snapshot(after: recheckAfter + 0.05)
                away.insert(id)
                departing.insert(id)
            case .closed:
                Log.debug("window \(id) of \(appName) stayed off every Space: closed")
                elements[id] = nil
                subscribed.remove(id)
            }
        }
        if !sentFirstSnapshot {
            let launching = launchingAtStart ? ", still launching when hyprdarwin attached" : ""
            let relists = relistRequestsBeforeFirstList > 0 ? ", after \(relistRequestsBeforeFirstList) re-list request(s)" : ""
            Log.info("AX for \(appName) (\(pid)): first window list at \(Log.sinceStart), \(infos.count) window(s)\(launching)\(relists)")
        }
        send(.windows(pid: pid, infos, away: away, departing: departing, initial: initial && !sentFirstSnapshot))
        sentFirstSnapshot = true
        if unreadable > 0 {
            notAnswering("\(unreadable) window(s) unreadable", notable: false)
        } else if observer != nil {
            answering()
        }
    }

    private enum Reading {
        case window(WindowInfo)
        /// Not a window to tile (another role or subrole, minimized, tiny).
        case unmanageable
        /// The app did not answer every read.
        case unsure
    }

    private func readInfo(_ element: AXUIElement, id: WindowID) -> Reading {
        guard let role = stringAttribute(element, kAXRoleAttribute) else { return .unsure }
        guard role == kAXWindowRole as String else { return .unmanageable }
        var value: CFTypeRef?
        let subrole: String
        switch AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) {
        case .success: subrole = value as? String ?? ""
        case .noValue, .attributeUnsupported: subrole = ""
        default: return .unsure
        }
        guard Self.admittedSubroles.contains(subrole) else { return .unmanageable }
        guard boolAttribute(element, kAXMinimizedAttribute) != true else { return .unmanageable }
        guard let frame = readFrame(element) else { return .unsure }
        guard frame.width > 30, frame.height > 30 else { return .unmanageable }
        var settable = DarwinBoolean(false)
        let resizable = AXUIElementIsAttributeSettable(element, kAXSizeAttribute as CFString, &settable) == .success ? settable.boolValue : true
        return .window(WindowInfo(
            id: id, pid: pid, bundleID: bundleID, appName: appName,
            title: stringAttribute(element, kAXTitleAttribute) ?? "",
            role: kAXWindowRole as String, subrole: subrole, frame: frame, isResizable: resizable,
            minSize: minimumSize(element)
        ))
    }

    /// The few apps that publish their minimum size do it as AXMinimumSize
    /// (or AXMinSize); huge values are "no minimum" sentinels.
    /// Attribute names as HyprMac reads them (HyprWindow.axMinimumSize()).
    private func minimumSize(_ element: AXUIElement) -> CGSize? {
        for name in ["AXMinimumSize", "AXMinSize"] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXValueGetTypeID() else { continue }
            var size = CGSize.zero
            guard AXValueGetValue(value as! AXValue, .cgSize, &size), size.width.isFinite, size.height.isFinite,
                  size.width >= 0, size.height >= 0, size.width < 10_000, size.height < 10_000,
                  size.width > 0 || size.height > 0 else { continue }
            return size
        }
        return nil
    }

    private func sendFocus() {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            send(.focused(pid: pid, nil))
            return
        }
        send(.focused(pid: pid, windowID(of: value as! AXUIElement)))
    }

    fileprivate func handle(_ notification: String, _ element: AXUIElement) {
        switch notification {
        case kAXWindowCreatedNotification, kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification:
            snapshot()
        case kAXUIElementDestroyedNotification:
            guard let id = elements.first(where: { CFEqual($0.value, element) })?.key else { return }
            elements[id] = nil
            subscribed.remove(id)
            departures.forget(id)
            send(.destroyed(pid: pid, id))
        case kAXMovedNotification, kAXResizedNotification:
            guard let id = elements.first(where: { CFEqual($0.value, element) })?.key,
                  let frame = readFrame(element) else { return }
            send(.frame(id, frame))
        case kAXTitleChangedNotification:
            guard let id = elements.first(where: { CFEqual($0.value, element) })?.key else { return }
            send(.title(id, stringAttribute(element, kAXTitleAttribute) ?? ""))
        case kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification:
            sendFocus()
        default:
            break
        }
    }

    // MARK: - AX helpers

    private func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return (value as? NSNumber)?.boolValue
    }

    private func readSize(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private func readFrame(_ element: AXUIElement) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point), let size = readSize(element) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func setPosition(_ element: AXUIElement, _ point: CGPoint) {
        var point = point
        guard let value = AXValueCreate(.cgPoint, &point) else { return }
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
    }

    private func setSize(_ element: AXUIElement, _ size: CGSize) {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
    }
}

// Runs on the worker's thread: the observer's source is on its run loop.
private func axObserverCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<AppWorker>.fromOpaque(refcon).takeUnretainedValue().handle(notification as String, element)
}
