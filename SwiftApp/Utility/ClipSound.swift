import AppKit
import AVFoundation
import Carbon
import Foundation
import os

final class ClipSoundEngine: @unchecked Sendable {
    static let shared = ClipSoundEngine()

    private let lock = NSLock()
    private let engine = AVAudioEngine()
    private var voices: [String: (node: AVAudioPlayerNode, buffer: AVAudioPCMBuffer)] = [:]
    private var configObserver: NSObjectProtocol?

    private init() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: OperationQueue()
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                guard self.idleStop != nil else { return }
                debugLog("[sound] audio configuration changed — restarting engine")
                self.startLocked()
            }
        }
    }

    func warm(_ names: [String]) {
        lock.withLock {
            for name in names {
                _ = voiceLocked(name)
            }
            startLocked()
            scheduleIdleStopLocked()
        }
    }

    func play(_ name: String) {
        lock.withLock {
            guard let voice = voiceLocked(name) else { return }
            if !engine.isRunning {
                startLocked()
                guard engine.isRunning else { return }
            }
            voice.node.scheduleBuffer(voice.buffer, at: nil, options: .interrupts)
            if !voice.node.isPlaying {
                voice.node.play()
            }
            scheduleIdleStopLocked()
        }
    }

    func shutdown() {
        lock.withLock {
            idleStop?.cancel()
            idleStop = nil
            stopLocked()
        }
    }

    private var idleStop: DispatchWorkItem?
    private let idleStopDelay: TimeInterval = 8

    private func scheduleIdleStopLocked() {
        idleStop?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                self.idleStop = nil
                self.stopLocked()
                debugLog("[sound] engine idle — stopped")
            }
        }
        idleStop = item
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + idleStopDelay, execute: item)
    }

    private func stopLocked() {
        guard engine.isRunning else { return }
        for voice in voices.values {
            voice.node.stop()
        }
        engine.stop()
    }

    private func startLocked() {
        guard !engine.isRunning else { return }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            errorLog("ClipSound: AVAudioEngine failed to start: \(error)")
        }
    }

    private func voiceLocked(_ name: String) -> (node: AVAudioPlayerNode, buffer: AVAudioPCMBuffer)? {
        if let voice = voices[name] { return voice }
        guard let url = ClipSound.url(for: name) else {
            errorLog("ClipSound: system sound \"\(name)\" not found in /System/Library/Sounds")
            return nil
        }
        let buffer: AVAudioPCMBuffer
        do {
            let file = try AVAudioFile(forReading: url)
            guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                             frameCapacity: AVAudioFrameCount(file.length)) else {
                errorLog("ClipSound: could not allocate buffer for \(url.path)")
                return nil
            }
            try file.read(into: pcm)
            buffer = pcm
        } catch {
            errorLog("ClipSound: failed to read \(url.path): \(error)")
            return nil
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
        let voice = (node: node, buffer: buffer)
        voices[name] = voice
        return voice
    }
}

enum ClipSound {
    static let copyEnabledKey = "ClipSoundCopyEnabled"
    static let pasteEnabledKey = "ClipSoundPasteEnabled"
    static let copySoundKey = "ClipSoundCopyName"
    static let pasteSoundKey = "ClipSoundPasteName"
    static let defaultCopySound = "Frog"
    static let defaultPasteSound = "Bottle"

    private static let soundsDirectory = URL(fileURLWithPath: "/System/Library/Sounds", isDirectory: true)
    private static let soundExtensions = ["aiff", "aif", "caf", "wav"]
    private static let watcherStarted = OSAllocatedUnfairLock(initialState: false)
    @MainActor
    private static func isCopyShortcut(keyCode: UInt16) -> Bool {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            errorLog("ClipSound: no ASCII-capable keyboard layout data — ⌘C/⌘X detection unavailable")
            return false
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { buffer -> Bool in
            guard let layout = buffer.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else {
                return false
            }
            var deadKeyState: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 4)
            let status = UCKeyTranslate(
                layout,
                keyCode,
                UInt16(kUCKeyActionDown),
                0,
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                characters.count,
                &length,
                &characters
            )
            guard status == noErr, length == 1 else { return false }
            return characters[0] == UniChar(UInt8(ascii: "c")) || characters[0] == UniChar(UInt8(ascii: "x"))
        }
    }
    private static let selectionWritingApps: Set<String> = ["com.tencent.xinWeChat"]
    private static let copyKeyWindowNs: UInt64 = 1_000_000_000
    private static let lastCopyKeyNs = OSAllocatedUnfairLock(initialState: UInt64(0))

    private static func shouldPlayCopy() -> Bool {
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              selectionWritingApps.contains(bundleID) else { return true }
        let now = DispatchTime.now().uptimeNanoseconds
        let pressedRecently = lastCopyKeyNs.withLock { last -> Bool in
            let recent = last != 0 && now &- last < copyKeyWindowNs
            if recent { last = 0 }
            return recent
        }
        if !pressedRecently {
            debugLog("[sound] skipped copy sound: \(bundleID) wrote the pasteboard without ⌘C/⌘X")
        }
        return pressedRecently
    }

    private static let watcherActive = OSAllocatedUnfairLock(initialState: false)
    @MainActor private static var keyMonitor: Any?

    static let availableSounds: [String] = {
        let urls = (try? FileManager.default.contentsOfDirectory(at: soundsDirectory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { soundExtensions.contains($0.pathExtension.lowercased()) }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }()

    static func url(for name: String) -> URL? {
        soundExtensions
            .map { soundsDirectory.appendingPathComponent(name).appendingPathExtension($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var isCopyEnabled: Bool {
        UserDefaults.standard.bool(forKey: copyEnabledKey)
    }

    static var isPasteEnabled: Bool {
        UserDefaults.standard.bool(forKey: pasteEnabledKey)
    }

    static var copySoundName: String {
        UserDefaults.standard.string(forKey: copySoundKey) ?? defaultCopySound
    }

    static var pasteSoundName: String {
        UserDefaults.standard.string(forKey: pasteSoundKey) ?? defaultPasteSound
    }

    static func playCopy() {
        guard isCopyEnabled else { return }
        play(named: copySoundName)
    }

    static func playPaste() {
        guard isPasteEnabled else { return }
        play(named: pasteSoundName)
    }

    static func preload() {
        var collected: [String] = []
        if isCopyEnabled { collected.append(copySoundName) }
        if isPasteEnabled { collected.append(pasteSoundName) }
        let names = collected
        guard !names.isEmpty else { return }
        DispatchQueue.global(qos: .userInteractive).async {
            ClipSoundEngine.shared.warm(names)
        }
    }

    @MainActor
    static func shutdown() {
        let wasActive = watcherActive.withLock { active -> Bool in
            defer { active = false }
            return active
        }
        if wasActive, let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        ClipSoundEngine.shared.shutdown()
    }

    static func play(named name: String) {
        ClipSoundEngine.shared.play(name)
        debugLog("[sound] played \(name)")
    }

    @MainActor
    static func startCaptureWatcher() {
        let alreadyStarted = watcherStarted.withLock { started -> Bool in
            defer { started = true }
            return started
        }
        guard !alreadyStarted else { return }
        watcherActive.withLock { $0 = true }
        preload()
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            guard isCopyEnabled, event.modifierFlags.contains(.command) else { return }
            if event.type == .flagsChanged {
                preload()
                return
            }
            guard MainActor.assumeIsolated({ isCopyShortcut(keyCode: event.keyCode) }) else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            lastCopyKeyNs.withLock { $0 = now }
            clipboard_nudge_monitor()
        }
        let thread = Thread {
            var seen = clipboard_capture_count()
            while true {
                let observed = clipboard_wait_for_capture(seen, 60_000)
                guard watcherActive.withLock({ $0 }) else { return }
                if observed > seen {
                    seen = observed
                    if isCopyEnabled && shouldPlayCopy() {
                        playCopy()
                    }
                }
            }
        }
        thread.name = "copyattach-capture-sound"
        thread.qualityOfService = .userInteractive
        thread.start()
    }
}
