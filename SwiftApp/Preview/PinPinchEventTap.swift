import AppKit
import Carbon
import CoreGraphics

struct PinHitTarget: Sendable {
    let windowNumber: Int
    let frame: NSRect
}

final class PinPinchEventTap: @unchecked Sendable {
    static let shared = PinPinchEventTap()

    private struct PendingUpdate {
        var windowNumber: Int
        var began: Bool
        var scaleFactor: CGFloat
        var ended: Bool
        var screenPoint: NSPoint
    }

    private let lock = NSLock()
    private var targetsStorage: [PinHitTarget] = []
    private var excludedWindowsStorage: Set<Int> = []
    private var activeWindowNumber: Int?
    private var ignoringGesture = false
    private var pendingUpdate: PendingUpdate?
    private var drainScheduled = false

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

    func updateTargets(_ targets: [PinHitTarget], excludedWindowNumbers: Set<Int>) {
        let shouldEnable = !targets.isEmpty
        let wasWanted: Bool = lock.withLock {
            targetsStorage = targets
            excludedWindowsStorage = excludedWindowNumbers
            if let active = activeWindowNumber, !targets.contains(where: { $0.windowNumber == active }) {
                activeWindowNumber = nil
                pendingUpdate = nil
            }
            return wanted
        }

        if shouldEnable {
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
            if pendingUpdate?.windowNumber == windowNumber {
                pendingUpdate = nil
            }
        }
    }

    func stop() {
        let (tap, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            wanted = false
            targetsStorage = []
            excludedWindowsStorage = []
            activeWindowNumber = nil
            ignoringGesture = false
            pendingUpdate = nil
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
        if let tap = lock.withLock({ eventTap }) {
            let newlyWanted = lock.withLock { () -> Bool in
                defer { wanted = true }
                return !wanted
            }
            if newlyWanted {
                beginActivity()
                debugLog("PinPinchEventTap: enabled")
            }
            CGEvent.tapEnable(tap: tap, enable: true)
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
        let tap = lock.withLock { () -> CFMachPort? in
            guard wanted else { return nil }
            wanted = false
            activeWindowNumber = nil
            ignoringGesture = false
            pendingUpdate = nil
            return eventTap
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        endActivity()
        debugLog("PinPinchEventTap: disabled")
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout {
            debugLog("PinPinchEventTap: re-enabled after timeout")
            applyEnabledState()
            return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByUserInput {
            scheduleReenableAfterSecureInput()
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
        var shouldStart = false
        var isBegan = false
        var snapshot: [PinHitTarget] = []
        var excluded: Set<Int> = []

        lock.lock()
        guard wanted else {
            lock.unlock()
            return Unmanaged.passUnretained(event)
        }
        if phase == .began {
            activeWindowNumber = nil
            ignoringGesture = false
            shouldStart = true
            isBegan = true
            snapshot = targetsStorage
            excluded = excludedWindowsStorage
        } else if let active = activeWindowNumber {
            targetWindow = active
        } else if !ignoringGesture, phase == .changed || phase == [] {
            shouldStart = true
            isBegan = true
            snapshot = targetsStorage
            excluded = excludedWindowsStorage
        }
        lock.unlock()

        if shouldStart {
            if let hit = Self.hitTestTopmostPin(at: quartzPoint, screenPoint: screenPoint,
                                                targets: snapshot, excludedWindows: excluded) {
                lock.lock()
                activeWindowNumber = hit
                lock.unlock()
                targetWindow = hit
            } else {
                if phase == .began {
                    lock.lock()
                    ignoringGesture = true
                    lock.unlock()
                }
                return Unmanaged.passUnretained(event)
            }
        }

        guard let winNum = targetWindow else {
            if phase == .ended || phase == .cancelled {
                lock.lock()
                ignoringGesture = false
                lock.unlock()
            }
            return Unmanaged.passUnretained(event)
        }

        let isEnded = phase == .ended || phase == .cancelled
        let step = max(0.2, 1.0 + nsEvent.magnification)
        var needSchedule = false

        lock.lock()
        if isEnded {
            activeWindowNumber = nil
            ignoringGesture = false
        }
        if var existing = pendingUpdate, existing.windowNumber == winNum, !(existing.ended && isBegan) {
            existing.began = existing.began || isBegan
            existing.scaleFactor *= step
            existing.ended = existing.ended || isEnded
            if isBegan {
                existing.screenPoint = screenPoint
            }
            pendingUpdate = existing
        } else {
            pendingUpdate = PendingUpdate(
                windowNumber: winNum,
                began: isBegan,
                scaleFactor: step,
                ended: isEnded,
                screenPoint: screenPoint
            )
        }
        if !drainScheduled {
            drainScheduled = true
            needSchedule = true
        }
        lock.unlock()

        if needSchedule {
            DispatchQueue.main.async { [self] in
                drainPendingOnMain()
            }
        }

        return nil
    }

    @MainActor
    private func drainPendingOnMain() {
        let update: PendingUpdate? = lock.withLock {
            drainScheduled = false
            let u = pendingUpdate
            pendingUpdate = nil
            return u
        }
        guard let update else { return }
        onPinch?(update.windowNumber, update.began, update.scaleFactor, update.ended, update.screenPoint)
    }

    private static func hitTestTopmostPin(at quartzPoint: CGPoint, screenPoint: NSPoint,
                                          targets: [PinHitTarget], excludedWindows: Set<Int>) -> Int? {
        let candidates = targets.filter { $0.frame.contains(screenPoint) }
        guard !candidates.isEmpty else { return nil }
        let candidateSet = Set(candidates.map(\.windowNumber))
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else {
            return candidates.first?.windowNumber
        }
        let floatingLayer = Int(CGWindowLevelForKey(.floatingWindow))
        let dockLayer = Int(CGWindowLevelForKey(.dockWindow))
        let screenSaverLayer = Int(CGWindowLevelForKey(.screenSaverWindow))
        let ourPID = Int(getpid())

        for info in list {
            guard let winNum = info[kCGWindowNumber as String] as? Int else { continue }
            if candidateSet.contains(winNum) {
                return winNum
            }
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
            return nil
        }
        return nil
    }

    private func applyEnabledState() {
        let (tap, enabled) = lock.withLock { (eventTap, wanted) }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: enabled)
    }

    private func scheduleReenableAfterSecureInput() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.lock.withLock({ self.wanted }) else { return }
            if IsSecureEventInputEnabled() {
                self.scheduleReenableAfterSecureInput()
            } else {
                self.applyEnabledState()
                debugLog("PinPinchEventTap: re-enabled after secure input ended")
            }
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
