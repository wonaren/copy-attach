import AppKit
import Carbon
import CoreGraphics

final class PinPinchEventTap: @unchecked Sendable {
    static let shared = PinPinchEventTap()

    private struct PendingUpdate {
        let windowNumber: Int
        let began: Bool
        var scaleFactor: CGFloat
        var ended: Bool
        let screenPoint: NSPoint
    }

    private let lock = NSLock()
    private var targetsStorage: Set<Int> = []
    private var excludedWindowsStorage: Set<Int> = []
    private var activeWindowNumber: Int?
    private var ignoringGesture = false
    private var pendingUpdates: [PendingUpdate] = []
    private var drainScheduled = false
    private var secureInputRetryScheduled = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activity: NSObjectProtocol?
    private var wanted = false
    private var loggedTapFailure = false

    @MainActor var onPinch: (@MainActor @Sendable (Int, Bool, CGFloat, Bool, NSPoint) -> Void)?

    private init() {}

    var isActive: Bool {
        lock.withLock { eventTap != nil && wanted }
    }

    func updateTargets(_ targets: Set<Int>, excludedWindowNumbers: Set<Int>) {
        let wasWanted: Bool = lock.withLock {
            targetsStorage = targets
            excludedWindowsStorage = excludedWindowNumbers
            if let active = activeWindowNumber, !targets.contains(active) {
                interruptGestureLocked()
                ignoringGesture = true
            }
            return wanted
        }

        if !targets.isEmpty {
            if !wasWanted {
                start()
            }
        } else if wasWanted {
            disable()
        }
    }

    func cancelActivePinch(for windowNumber: Int) {
        lock.withLock {
            if activeWindowNumber == windowNumber {
                activeWindowNumber = nil
                ignoringGesture = true
            }
            pendingUpdates.removeAll { $0.windowNumber == windowNumber }
        }
    }

    func stop() {
        let (tap, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            wanted = false
            targetsStorage = []
            excludedWindowsStorage = []
            activeWindowNumber = nil
            ignoringGesture = false
            pendingUpdates.removeAll()
            let t = eventTap
            let s = runLoopSource
            eventTap = nil
            runLoopSource = nil
            return (t, s)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopSourceInvalidate(source)
        }
        endActivity()
    }

    @discardableResult
    private func start() -> Bool {
        if lock.withLock({ eventTap != nil }) {
            let newlyWanted = lock.withLock { () -> Bool in
                defer { wanted = true }
                return !wanted
            }
            if newlyWanted {
                beginActivity()
                debugLog("PinPinchEventTap: enabled")
            }
            applyEnabledState()
            return true
        }

        let mask = CGEventMask(1 << 29) | CGEventMask(1 << 30)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let instance = Unmanaged<PinPinchEventTap>.fromOpaque(refcon).takeUnretainedValue()
                return instance.handle(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            let shouldLog = lock.withLock { () -> Bool in
                guard !loggedTapFailure else { return false }
                loggedTapFailure = true
                return true
            }
            if shouldLog {
                errorLog("PinPinchEventTap: CGEvent.tapCreate failed (check Accessibility permission)")
            }
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            errorLog("PinPinchEventTap: failed to create run loop source")
            return false
        }

        lock.withLock {
            eventTap = tap
            runLoopSource = source
            wanted = true
            loggedTapFailure = false
        }
        beginActivity()

        let thread = Thread { [self] in
            if let source = lock.withLock({ runLoopSource }) {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            }
            applyEnabledState()
            CFRunLoopRun()
        }
        thread.name = "PinPinchEventTap"
        thread.qualityOfService = .userInteractive
        thread.start()

        debugLog("PinPinchEventTap: started")
        return true
    }

    private func disable() {
        lock.withLock {
            wanted = false
            interruptGestureLocked()
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        }
        endActivity()
        debugLog("PinPinchEventTap: disabled")
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.withLock { interruptGestureLocked() }
            if type == .tapDisabledByTimeout {
                debugLog("PinPinchEventTap: interrupted by timeout")
                applyEnabledState()
            } else {
                scheduleReenableAfterSecureInput()
            }
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .magnify else {
            return Unmanaged.passUnretained(event)
        }

        let phase = nsEvent.phase
        if phase == .mayBegin {
            return Unmanaged.passUnretained(event)
        }

        let quartzPoint = event.location
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let screenPoint = NSPoint(x: quartzPoint.x, y: primaryHeight - quartzPoint.y)

        var targetWindow: Int?
        var isBegan = false
        var snapshot: Set<Int> = []
        var excluded: Set<Int> = []

        lock.lock()
        guard wanted else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        if phase == .began {
            interruptGestureLocked()
            isBegan = true
            snapshot = targetsStorage
            excluded = excludedWindowsStorage
        } else if let active = activeWindowNumber {
            targetWindow = active
        } else if !ignoringGesture, phase == .changed || phase == [] {
            isBegan = true
            snapshot = targetsStorage
            excluded = excludedWindowsStorage
        }
        lock.unlock()

        if isBegan {
            targetWindow = Self.hitTestTopmostPin(at: quartzPoint, targets: snapshot, excludedWindows: excluded)
        }

        let isEnded = phase == .ended || phase == .cancelled
        let step = max(0.2, 1.0 + nsEvent.magnification)
        return lock.withLock {
            guard wanted else { return Unmanaged.passUnretained(event) }
            guard let winNum = targetWindow, targetsStorage.contains(winNum),
                  isBegan ? !ignoringGesture : activeWindowNumber == winNum else {
                if isEnded { ignoringGesture = false }
                if phase == .began { ignoringGesture = true }
                return Unmanaged.passUnretained(event)
            }
            activeWindowNumber = isEnded ? nil : winNum
            if isEnded { ignoringGesture = false }
            if !isBegan, let last = pendingUpdates.indices.last,
               pendingUpdates[last].windowNumber == winNum, !pendingUpdates[last].ended {
                pendingUpdates[last].scaleFactor *= step
                pendingUpdates[last].ended = isEnded
            } else {
                pendingUpdates.append(PendingUpdate(windowNumber: winNum, began: isBegan, scaleFactor: step,
                                                    ended: isEnded, screenPoint: screenPoint))
            }
            scheduleDrainLocked()
            return nil
        }
    }

    private func interruptGestureLocked() {
        ignoringGesture = false
        guard let windowNumber = activeWindowNumber else { return }
        activeWindowNumber = nil
        if let last = pendingUpdates.last, last.windowNumber == windowNumber, !last.ended {
            pendingUpdates.removeLast()
        }
        pendingUpdates.append(PendingUpdate(windowNumber: windowNumber, began: false, scaleFactor: 1,
                                            ended: true, screenPoint: .zero))
        scheduleDrainLocked()
    }

    private func scheduleDrainLocked() {
        guard !drainScheduled else { return }
        drainScheduled = true
        DispatchQueue.main.async { [self] in drainPendingOnMain() }
    }

    @MainActor
    private func drainPendingOnMain() {
        let updates = lock.withLock {
            drainScheduled = false
            let updates = pendingUpdates
            pendingUpdates = []
            return updates
        }
        for update in updates {
            onPinch?(update.windowNumber, update.began, update.scaleFactor, update.ended, update.screenPoint)
        }
    }

    private static func hitTestTopmostPin(at quartzPoint: CGPoint, targets: Set<Int>,
                                          excludedWindows: Set<Int>) -> Int? {
        guard !targets.isEmpty else { return nil }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            errorLog("PinPinchEventTap: could not read on-screen windows")
            return nil
        }
        let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let ourPID = Int(getpid())

        for info in list {
            guard let winNum = info[kCGWindowNumber as String] as? Int else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            if layer < floatingLayer {
                return nil
            }
            if layer == dockLayer || layer >= screenSaverLayer {
                continue
            }
            let ownerPID = info[kCGWindowOwnerPID as String] as? Int ?? 0
            if ownerPID == ourPID, excludedWindows.contains(winNum) {
                continue
            }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(quartzPoint) else { continue }
            return targets.contains(winNum) ? winNum : nil
        }
        return nil
    }

    private func applyEnabledState() {
        let waitForSecureInput = lock.withLock {
            guard let eventTap else { return false }
            let wait = wanted && IsSecureEventInputEnabled()
            CGEvent.tapEnable(tap: eventTap, enable: wanted && !wait)
            return wait
        }
        if waitForSecureInput { scheduleReenableAfterSecureInput() }
    }

    private func scheduleReenableAfterSecureInput() {
        let scheduled = lock.withLock {
            guard wanted, !secureInputRetryScheduled else { return false }
            secureInputRetryScheduled = true
            return true
        }
        guard scheduled else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
            lock.withLock { secureInputRetryScheduled = false }
            applyEnabledState()
        }
    }

    private func beginActivity() {
        lock.withLock {
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Pin window pinch zoom"
            )
        }
    }

    private func endActivity() {
        let token = lock.withLock { () -> NSObjectProtocol? in
            defer { activity = nil }
            return activity
        }
        guard let token else { return }
        ProcessInfo.processInfo.endActivity(token)
    }
}
