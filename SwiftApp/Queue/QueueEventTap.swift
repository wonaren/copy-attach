import AppKit
import Carbon
import CoreGraphics

final class QueueEventTap: @unchecked Sendable {
    static let shared = QueueEventTap()

    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var activity: NSObjectProtocol?
    private var running = false
    private var generation: UInt64 = 0

    var isRunning: Bool { lock.withLock { running } }

    private static let escapeDoubleTapWindow: UInt64 = 700_000_000

    private var lastEscapeUptime: UInt64 = 0

    private init() {}

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }

        let mask = (1 << CGEventType.keyDown.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let refcon = refcon {
                    let tapInstance = Unmanaged<QueueEventTap>.fromOpaque(refcon).takeUnretainedValue()
                    tapInstance.handleDisabled(type)
                }
                return Unmanaged.passUnretained(event)
            }

            guard type == .keyDown else {
                return Unmanaged.passUnretained(event)
            }

            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let tapInstance = Unmanaged<QueueEventTap>.fromOpaque(refcon).takeUnretainedValue()

            guard tapInstance.isRunning else {
                return Unmanaged.passUnretained(event)
            }

            if event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
                return Unmanaged.passUnretained(event)
            }

            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags

            let relevantModifiers: CGEventFlags = [
                .maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn,
            ]
            let modifiers = flags.intersection(relevantModifiers)

            if keyCode == 53 && modifiers.isEmpty {
                let now = DispatchTime.now().uptimeNanoseconds
                let isDoubleTap = tapInstance.lock.withLock { () -> Bool in
                    if tapInstance.lastEscapeUptime != 0,
                       now &- tapInstance.lastEscapeUptime < QueueEventTap.escapeDoubleTapWindow {
                        tapInstance.lastEscapeUptime = 0
                        return true
                    }
                    tapInstance.lastEscapeUptime = now
                    return false
                }
                if isDoubleTap {
                    DispatchQueue.main.async {
                        PasteQueueManager.shared.cancel()
                    }
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }

            if keyCode == 9 && modifiers == [.maskCommand, .maskShift] {
                DispatchQueue.main.async {
                    PasteQueueManager.shared.skipCurrent()
                }
                return nil
            }

            if keyCode == 9 && modifiers == .maskCommand {
                DispatchQueue.main.async {
                    PasteQueueManager.shared.pasteCurrent()
                }
                return nil
            }

            return Unmanaged.passUnretained(event)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: refcon
        ) else {
            errorLog("QueueEventTap: CGEvent.tapCreate failed (check Accessibility permission)")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let token = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Paste queue event tap"
        )
        let currentGeneration = lock.withLock { () -> UInt64? in
            guard !running else { return nil }
            running = true
            generation &+= 1
            eventTap = tap
            runLoopSource = source
            lastEscapeUptime = 0
            activity = token
            return generation
        }
        guard let currentGeneration else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            ProcessInfo.processInfo.endActivity(token)
            return true
        }

        CGEvent.tapEnable(tap: tap, enable: true)
        let thread = Thread { [weak self] in
            guard let self else { return }
            let loop = CFRunLoopGetCurrent()
            let attached = self.lock.withLock { () -> Bool in
                guard self.running, self.generation == currentGeneration else { return false }
                if let source = self.runLoopSource {
                    CFRunLoopAddSource(loop, source, .commonModes)
                }
                return true
            }
            guard attached else { return }
            while self.lock.withLock({ self.running && self.generation == currentGeneration }) {
                CFRunLoopRunInMode(.defaultMode, 0.25, false)
            }
        }
        thread.name = "QueueEventTap"
        thread.qualityOfService = .userInteractive
        thread.start()

        debugLog("QueueEventTap: started successfully")
        return true
    }

    func stop() {
        let state = lock.withLock { () -> (CFMachPort?, NSObjectProtocol?) in
            guard running else { return (nil, nil) }
            running = false
            lastEscapeUptime = 0
            let tap = eventTap
            let token = activity
            eventTap = nil
            runLoopSource = nil
            activity = nil
            return (tap, token)
        }
        guard state.0 != nil || state.1 != nil else { return }
        if let tap = state.0 {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let token = state.1 {
            ProcessInfo.processInfo.endActivity(token)
        }
        debugLog("QueueEventTap: stopped")
    }

    private func handleDisabled(_ type: CGEventType) {
        if type == .tapDisabledByUserInput {
            scheduleReenableAfterSecureInput()
            return
        }
        reEnable()
    }

    private func reEnable() {
        let tap = lock.withLock { running ? eventTap : nil }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        debugLog("QueueEventTap: re-enabled after system throttle")
    }

    private func scheduleReenableAfterSecureInput() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.isRunning else { return }
            if IsSecureEventInputEnabled() {
                self.scheduleReenableAfterSecureInput()
            } else {
                self.reEnable()
                debugLog("QueueEventTap: re-enabled after secure input ended")
            }
        }
    }
}
