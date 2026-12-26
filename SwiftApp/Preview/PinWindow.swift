import AppKit

@MainActor
final class PinWindow: NSPanel {
    enum Edge { case left, right }

    private enum Mode { case floating, docked, peeked }

    @MainActor
    private final class FrameSpringTarget: NSObject {
        weak var owner: PinWindow?

        @available(macOS 14.0, *)
        @objc func step(_ link: CADisplayLink) {
            owner?.advanceSpring(fallbackDt: link.targetTimestamp - link.timestamp)
        }

        @objc func tick(_ timer: Timer) {
            owner?.advanceSpring(fallbackDt: timer.timeInterval)
        }
    }

    private struct PinchSession {
        let baseSize: NSSize
        let anchorPoint: NSPoint
        let anchorFrac: NSPoint
        var scale: CGFloat
    }

    private static var open: Set<PinWindow> = []
    private static var byEntry: [Int: PinWindow] = [:]
    private static let peekLinger: CGFloat = 40
    private static let growRamp: CGFloat = 180
    private static let dockEdgeDistance: CGFloat = 36
    private static let undockInwardThreshold: CGFloat = 40
    private static let minShortSide: CGFloat = 120

    static func naturalSize(image: DecodedImage, screen: NSScreen?) -> NSSize {
        let scale = screen?.backingScaleFactor ?? 2
        var size: NSSize
        if let s = image.surface {
            size = NSSize(width: CGFloat(s.pixelWidth) / scale, height: CGFloat(s.pixelHeight) / scale)
        } else {
            size = image.image?.size ?? NSSize(width: 200, height: 200)
        }
        if let visible = screen?.visibleFrame {
            let box = NSSize(width: visible.width * 0.4, height: visible.height * 0.4)
            var fit = min(1, box.width / size.width, box.height / size.height)
            let shortSide = min(size.width, size.height) * fit
            if shortSide < minShortSide {
                let room = min(visible.width / size.width, visible.height / size.height)
                fit = max(fit, min(minShortSide / min(size.width, size.height), room))
            }
            size = NSSize(width: size.width * fit, height: size.height * fit)
        }
        return size
    }

    @discardableResult
    static func pin(image: DecodedImage, item: ClipboardItem, center: NSPoint, animated: Bool = true) -> PinWindow {
        if let existing = byEntry[item.id] {
            existing.bringToFront()
            return existing
        }
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
        let size = naturalSize(image: image, screen: screen)
        let target = Self.clampOnScreen(NSRect(x: center.x - size.width / 2,
                                               y: center.y - size.height / 2,
                                               width: size.width, height: size.height))
        let window = PinWindow(frame: target, image: image, item: item)
        window.fullSize = target.size
        window.miniSize = Self.miniSize(for: item, within: target.size)
        window.restoreFrame = target
        open.insert(window)
        byEntry[item.id] = window
        window.orderFrontRegardless()
        if animated {
            window.appear()
        } else {
            window.displayIfNeeded()
            CATransaction.flush()
        }
        Self.syncPinchTap()
        window.persistPinFile(item: item)
        return window
    }

    @discardableResult
    static func pin(image: DecodedImage, item: ClipboardItem, from startFrame: NSRect, targetCenter: NSPoint? = nil) -> PinWindow {
        if let existing = byEntry[item.id] {
            existing.bringToFront()
            return existing
        }
        let target: NSRect
        if let center = targetCenter {
            let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
            let size = naturalSize(image: image, screen: screen)
            target = Self.clampOnScreen(NSRect(x: center.x - size.width / 2,
                                               y: center.y - size.height / 2,
                                               width: size.width, height: size.height))
        } else {
            target = Self.clampOnScreen(startFrame)
        }
        let window = PinWindow(frame: startFrame, image: image, item: item)
        window.fullSize = target.size
        window.miniSize = Self.miniSize(for: item, within: target.size)
        window.restoreFrame = target
        open.insert(window)
        byEntry[item.id] = window
        window.orderFrontRegardless()
        window.displayIfNeeded()
        CATransaction.flush()
        if target != startFrame {
            window.animateFrame(to: target, duration: 0.24)
        }
        Self.syncPinchTap()
        window.persistPinFile(item: item)
        return window
    }

    private static func fileURL(forEntry entryId: Int) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CopyAttach", isDirectory: true)
            .appendingPathComponent("Pin", isDirectory: true)
            .appendingPathComponent("pin-\(entryId).png")
    }

    static func cleanupStalePinFiles() {
        Task.detached(priority: .utility) {
            let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("CopyAttach", isDirectory: true)
                .appendingPathComponent("Pin", isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified < cutoff {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    static func focus(entryId: Int) -> Bool {
        guard let existing = byEntry[entryId] else { return false }
        existing.bringToFront()
        return true
    }

    let entryId: Int

    private let pinView: PinView
    private var fullSize: NSSize = .zero
    private var dragFullSize: NSSize = .zero
    private(set) var miniSize: NSSize = .zero
    private var restoreFrame: NSRect = .zero
    private var mode: Mode = .floating
    private var edge: Edge = .right
    private var hostScreen: NSScreen?
    private weak var dock: PinDock?
    private var peekArmed = true
    private var dockAnchor: NSPoint = .zero
    private var hoverMonitor: Task<Void, Never>?
    private var dragAnchor: NSPoint = .zero
    private var dragSpringTarget: NSRect?
    private var isDragging = false
    private var isLeavingDock = false
    private var dockDragStartedPeeked = false
    private var dockDragYOffset: CGFloat = 0
    private var dockPeakEdgeX: CGFloat = 0
    private var undockRampOffset: CGFloat = 0
    private var pinchSession: PinchSession?
    private let springDriver = FrameSpringTarget()
    private var springLink: AnyObject?
    private var springTimer: Timer?
    private var springRunning: Bool { springLink != nil || springTimer != nil }
    private var springCurrent: NSRect?
    private var springTarget: NSRect?
    private var springLastTime: CFTimeInterval = 0
    private var springVelocity: (x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) = (0, 0, 0, 0)
    private var springOmega: CGFloat = 30
    private var springPreviousSize: NSSize = .zero
    private var springCompletion: (@MainActor @Sendable () -> Void)?
    var pinFileURL: URL?

    private func persistPinFile(item: ClipboardItem) {
        guard let data = item.imageData else {
            errorLog("Pin: failed to load PNG for persistence, entry \(item.id)")
            return
        }
        let url = Self.fileURL(forEntry: item.id)
        pinFileURL = url
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch {
                errorLog("Pin: failed to persist pin file \(url.lastPathComponent): \(error)")
            }
        }
    }

    private init(frame: NSRect, image: DecodedImage, item: ClipboardItem) {
        entryId = item.id
        pinView = PinView(image: image, item: item)
        super.init(contentRect: frame,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        animationBehavior = .none
        contentView = pinView
        springDriver.owner = self
    }

    override var canBecomeKey: Bool { false }

    var isDocked: Bool { mode != .floating }
    var isPinching: Bool { pinchSession != nil }

    private static func syncPinchTap() {
        PinPinchEventTap.shared.onPinch = { windowNumber, began, scaleFactor, ended, screenPoint in
            guard let pin = open.first(where: { $0.windowNumber == windowNumber }) else { return }
            pin.handlePinch(began: began, scaleFactor: scaleFactor, ended: ended, at: screenPoint)
        }
        let targets = Set(open.compactMap { pin -> Int? in
            guard pin.mode == .floating, !pin.isDragging, !pin.ignoresMouseEvents else { return nil }
            return pin.windowNumber
        })
        let excluded = Set(NSApp.windows.compactMap { $0.ignoresMouseEvents ? $0.windowNumber : nil })
        PinPinchEventTap.shared.updateTargets(targets, excludedWindowNumbers: excluded)
    }

    private func cancelPinch() {
        pinchSession = nil
        PinPinchEventTap.shared.cancelActivePinch(for: windowNumber)
    }

    private func appear() {
        let target = frame
        let duration = ReduceMotion.duration(0.2)
        guard duration > 0 else { return }
        alphaValue = 0
        let shrunk = NSRect(x: target.midX - target.width * 0.47,
                            y: target.midY - target.height * 0.47,
                            width: target.width * 0.94,
                            height: target.height * 0.94)
        applyImmediateFrame(shrunk)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
        }
        animateFrame(to: target, duration: duration)
    }

    func destroy() {
        Self.byEntry[entryId] = nil
        cancelPinch()
        stopSpring()
        stopHoverMonitor()
        dock?.remove(self)
        dock = nil
        let duration = ReduceMotion.duration(0.15)
        ignoresMouseEvents = true
        Self.syncPinchTap()
        guard duration > 0 else {
            alphaValue = 0
            remove()
            return
        }
        let target = frame.insetBy(dx: frame.width * 0.02, dy: frame.height * 0.02)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0
            self.animator().setFrame(target, display: true)
        }, completionHandler: { MainActor.assumeIsolated { self.remove() } })
    }

    func fadeOutForDrag() {
        cancelPinch()
        ignoresMouseEvents = true
        Self.syncPinchTap()
        let duration = ReduceMotion.duration(0.15)
        guard duration > 0 else {
            alphaValue = 0
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            self.animator().alphaValue = 0
        }
    }

    func restoreAfterCancelledDrag() {
        if let dock {
            dock.commitMove(self, to: frame.midY)
            animateFrame(to: mode == .peeked ? dock.peekFrame(for: self) : dock.earFrame(for: self), duration: 0.14)
        }
        ignoresMouseEvents = false
        cancelDrag()
        let duration = ReduceMotion.duration(0.15)
        guard duration > 0 else {
            alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            self.animator().alphaValue = 1
        }
    }

    func remove() {
        cancelPinch()
        stopSpring()
        stopHoverMonitor()
        dock?.remove(self)
        dock = nil
        close()
        Self.open.remove(self)
        if Self.byEntry[entryId] === self { Self.byEntry[entryId] = nil }
        Self.syncPinchTap()
        if let url = pinFileURL {
            pinFileURL = nil
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    func moveCentered(to point: NSPoint) {
        if isDocked { expand() }
        let target = Self.clampOnScreen(NSRect(x: point.x - frame.width / 2,
                                               y: point.y - frame.height / 2,
                                               width: frame.width, height: frame.height))
        restoreFrame = target
        animateFrame(to: target, duration: 0.18)
    }

    func bringToFront() {
        if isDocked { expand() }
        orderFrontRegardless()
        guard let layer = contentView?.layer, ReduceMotion.duration(0.2) > 0 else { return }
        let pulse = CAKeyframeAnimation(keyPath: "transform.scale")
        pulse.values = [1.0, 0.97, 1.0]
        pulse.keyTimes = [0, 0.5, 1]
        pulse.duration = 0.2
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "pinPulse")
    }

    func beginDrag(at point: NSPoint) {
        cancelPinch()
        dragSpringTarget = springTarget
        stopSpring()
        isDragging = true
        isLeavingDock = mode != .floating
        dockDragStartedPeeked = mode == .peeked
        dockDragYOffset = frame.midY - point.y
        dockPeakEdgeX = point.x
        undockRampOffset = 0
        dragFullSize = mode == .floating ? (dragSpringTarget ?? frame).size : restoreFrame.size
        dragAnchor = NSPoint(x: (point.x - frame.minX) / max(frame.width, 1),
                             y: (point.y - frame.minY) / max(frame.height, 1))
        if isLeavingDock {
            orderFrontRegardless()
            dock?.collapsePeers(except: self)
        }
        Self.syncPinchTap()
    }

    func cancelDrag() {
        isDragging = false
        isLeavingDock = false
        undockRampOffset = 0
        if let target = dragSpringTarget {
            dragSpringTarget = nil
            animateFrame(to: target, duration: 0.18)
        }
        Self.syncPinchTap()
    }

    func drag(to point: NSPoint) {
        dragSpringTarget = nil
        if springRunning { stopSpring() }
        if isLeavingDock, let dock, !dock.members.isEmpty {
            let visible = dock.screen.visibleFrame
            let inwardPull: CGFloat
            let distanceFromEdge: CGFloat
            switch edge {
            case .right:
                dockPeakEdgeX = max(dockPeakEdgeX, point.x)
                inwardPull = dockPeakEdgeX - point.x
                distanceFromEdge = max(0, visible.maxX - point.x)
            case .left:
                dockPeakEdgeX = min(dockPeakEdgeX, point.x)
                inwardPull = point.x - dockPeakEdgeX
                distanceFromEdge = max(0, point.x - visible.minX)
            }
            let shouldUndock = dockDragStartedPeeked
                ? inwardPull > Self.undockInwardThreshold
                : (inwardPull > Self.undockInwardThreshold || distanceFromEdge > Self.undockInwardThreshold + PinDock.earWidth)
            if !shouldUndock {
                let desiredMidY = point.y + dockDragYOffset
                let next = dock.move(self, to: desiredMidY, isPeeked: dockDragStartedPeeked)
                let sizeChanged = abs(next.width - frame.width) > 0.1 || abs(next.height - frame.height) > 0.1
                setFrame(next, display: true)
                if sizeChanged {
                    invalidateShadow()
                }
                return
            }
            isLeavingDock = false
            mode = .floating
            hostScreen = nil
            stopHoverMonitor()
            dragFullSize = restoreFrame.size
            undockRampOffset = max(0, distanceFromEdge - 30)
            self.dock = nil
            dock.remove(self)
        }
        let next = dragFrame(at: point)
        let sizeChanged = abs(next.width - frame.width) > 0.1 || abs(next.height - frame.height) > 0.1
        setFrame(next, display: true)
        if sizeChanged {
            invalidateShadow()
        }
    }

    func endDrag(at point: NSPoint) {
        isDragging = false
        undockRampOffset = 0
        if isLeavingDock, let dock {
            isLeavingDock = false
            let desiredMidY = point.y + dockDragYOffset
            dock.commitMove(self, to: desiredMidY)
            if dockDragStartedPeeked, holdZone.contains(point) {
                mode = .peeked
                animateFrame(to: dock.peekFrame(for: self), duration: 0.14)
            } else {
                mode = .docked
                peekArmed = dockDragStartedPeeked
                dockAnchor = point
                animateFrame(to: dock.earFrame(for: self), duration: 0.16)
            }
            return
        }
        let full = NSRect(x: point.x - dragAnchor.x * dragFullSize.width,
                          y: point.y - dragAnchor.y * dragFullSize.height,
                          width: dragFullSize.width,
                          height: dragFullSize.height)
        if nearestEdgeDistance(to: point) <= Self.dockEdgeDistance {
            dock(to: nearestEdge(to: point), restoring: full, pointer: point)
        } else {
            mode = .floating
            peekArmed = true
            restoreFrame = Self.clampOnScreen(full)
            animateFrame(to: restoreFrame, duration: 0.18)
        }
        Self.syncPinchTap()
    }

    private func dragFrame(at point: NSPoint) -> NSRect {
        let t: CGFloat
        if undockRampOffset > 0 {
            let distance = nearestEdgeDistance(to: point)
            let progress = max(0, min(1, (distance - undockRampOffset) / Self.growRamp))
            if progress >= 1 {
                undockRampOffset = 0
            }
            t = progress
        } else {
            t = 1 - edgeProgress(at: point)
        }
        let from = dragFullSize
        let width = miniSize.width + (from.width - miniSize.width) * t
        let height = miniSize.height + (from.height - miniSize.height) * t
        return NSRect(x: point.x - dragAnchor.x * width,
                      y: point.y - dragAnchor.y * height,
                      width: width, height: height)
    }

    private func nearestEdgeDistance(to point: NSPoint) -> CGFloat {
        guard let screen = Self.screen(containing: point) else { return .infinity }
        let visible = screen.visibleFrame
        let leftDist = Self.isSharedEdge(.left, on: screen) ? CGFloat.infinity : max(0, point.x - visible.minX)
        let rightDist = Self.isSharedEdge(.right, on: screen) ? CGFloat.infinity : max(0, visible.maxX - point.x)
        return min(leftDist, rightDist)
    }

    private func edgeProgress(at point: NSPoint) -> CGFloat {
        let distance = nearestEdgeDistance(to: point)
        guard distance.isFinite else { return 0 }
        return max(0, min(1, 1 - distance / Self.growRamp))
    }

    private func nearestEdge(to point: NSPoint) -> Edge {
        guard let screen = Self.screen(containing: point) else { return .right }
        let visible = screen.visibleFrame
        let leftDist = Self.isSharedEdge(.left, on: screen) ? CGFloat.infinity : max(0, point.x - visible.minX)
        let rightDist = Self.isSharedEdge(.right, on: screen) ? CGFloat.infinity : max(0, visible.maxX - point.x)
        return leftDist < rightDist ? .left : .right
    }

    static func isSharedEdge(_ edge: Edge, on screen: NSScreen) -> Bool {
        for other in NSScreen.screens where other !== screen {
            let verticalOverlap = min(screen.frame.maxY, other.frame.maxY) - max(screen.frame.minY, other.frame.minY)
            guard verticalOverlap > 1 else { continue }
            switch edge {
            case .left:
                if abs(other.frame.maxX - screen.frame.minX) <= 1 { return true }
            case .right:
                if abs(other.frame.minX - screen.frame.maxX) <= 1 { return true }
            }
        }
        return false
    }

    func dock(to newEdge: Edge, restoring: NSRect, pointer: NSPoint) {
        guard let targetScreen = Self.screen(containing: pointer) else {
            errorLog("Pin: no screen available for docking")
            return
        }
        if Self.isSharedEdge(newEdge, on: targetScreen) { return }
        let anchorY = (springTarget ?? frame).midY
        cancelPinch()
        stopSpring()
        restoreFrame = Self.clampOnScreen(restoring)
        edge = newEdge
        hostScreen = targetScreen
        mode = .docked
        let column = PinDock.dock(for: targetScreen, edge: newEdge)
        dock = column
        column.insert(self, near: anchorY > 0 ? anchorY : pointer.y)
        peekArmed = false
        dockAnchor = pointer
        startHoverMonitor()
        Self.syncPinchTap()
        animateFrame(to: column.earFrame(for: self), duration: 0.22)
    }

    func applyDockFrame(_ target: NSRect, animated: Bool) {
        if mode == .peeked {
            mode = .docked
        }
        if hoverMonitor == nil {
            startHoverMonitor()
        }
        if animated {
            animateFrame(to: target, duration: 0.18)
        } else {
            applyImmediateFrame(target)
        }
    }

    func collapseToEar() {
        guard mode == .peeked, let dock else { return }
        mode = .docked
        animateFrame(to: dock.earFrame(for: self), duration: 0.14)
    }

    func expand() {
        guard mode != .floating else { return }
        mode = .floating
        hostScreen = nil
        peekArmed = true
        stopHoverMonitor()
        dock?.remove(self)
        dock = nil
        restoreFrame = Self.clampOnScreen(restoreFrame)
        Self.syncPinchTap()
        animateFrame(to: restoreFrame, duration: 0.24)
    }

    private static var isAnyDragging: Bool {
        open.contains { $0.isDragging }
    }

    func containsTrigger(_ point: NSPoint) -> Bool {
        mode == .docked && triggerZone.contains(point)
    }

    private func startHoverMonitor() {
        guard hoverMonitor == nil else { return }
        hoverMonitor = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 40_000_000)
                guard !Task.isCancelled else { return }
                tickHover()
            }
        }
    }

    private func stopHoverMonitor() {
        hoverMonitor?.cancel()
        hoverMonitor = nil
    }

    private func tickHover() {
        guard !Self.isAnyDragging else { return }
        let pointer = NSEvent.mouseLocation
        switch mode {
        case .floating:
            return
        case .docked:
            if !peekArmed {
                if hypot(pointer.x - dockAnchor.x, pointer.y - dockAnchor.y) > 6 { peekArmed = true }
                return
            }
            guard triggerZone.contains(pointer), let dock else { return }
            mode = .peeked
            dock.collapsePeers(except: self)
            orderFrontRegardless()
            animateFrame(to: dock.peekFrame(for: self), duration: 0.16)
        case .peeked:
            guard let dock else { return }
            if dock.hasHoveredTrigger(except: self, at: pointer) || !holdZone.contains(pointer) {
                mode = .docked
                peekArmed = true
                animateFrame(to: dock.earFrame(for: self), duration: 0.18)
            }
        }
    }

    private var triggerZone: NSRect {
        guard let dock else { return frame }
        let ear = dock.earFrame(for: self)
        let visible = dock.screen.visibleFrame
        let xMin: CGFloat
        let xMax: CGFloat
        switch dock.edge {
        case .right:
            xMin = visible.maxX - PinDock.earWidth - 4
            xMax = max(visible.maxX, dock.screen.frame.maxX) + 2
        case .left:
            xMin = min(visible.minX, dock.screen.frame.minX) - 2
            xMax = visible.minX + PinDock.earWidth + 4
        }
        return NSRect(x: xMin, y: ear.minY - 1, width: xMax - xMin, height: ear.height + 2)
    }

    private var holdZone: NSRect {
        guard let dock else { return frame }
        let peek = dock.peekFrame(for: self)
        let visible = dock.screen.visibleFrame
        let xMin: CGFloat
        let xMax: CGFloat
        switch dock.edge {
        case .right:
            xMin = peek.minX - 24
            xMax = max(visible.maxX, dock.screen.frame.maxX) + 2
        case .left:
            xMin = min(visible.minX, dock.screen.frame.minX) - 2
            xMax = peek.maxX + 24
        }
        return NSRect(x: xMin, y: peek.minY - 12, width: xMax - xMin, height: peek.height + 24)
    }

    private var screenFrame: NSRect {
        let targetScreen = mode == .floating ? (screen ?? NSScreen.main) : (hostScreen ?? screen ?? NSScreen.main)
        return targetScreen?.frame ?? frame
    }

    private func animateFrame(to target: NSRect, duration: TimeInterval,
                              completion: (@MainActor @Sendable () -> Void)? = nil) {
        let duration = ReduceMotion.duration(duration)
        guard duration > 0, pinView.window != nil else {
            applyImmediateFrame(target)
            completion?()
            return
        }
        if !springRunning, target == frame {
            completion?()
            return
        }
        if springRunning, springTarget == target {
            springCompletion = completion
            return
        }
        springTarget = target
        springOmega = 7.0 / max(duration, 0.05)
        springCompletion = completion
        if !springRunning {
            springCurrent = frame
            springLastTime = CACurrentMediaTime()
            springPreviousSize = frame.size
            if #available(macOS 14.0, *) {
                let link = pinView.displayLink(target: springDriver, selector: #selector(FrameSpringTarget.step(_:)))
                link.add(to: .main, forMode: .common)
                springLink = link
            } else {
                let timer = Timer(timeInterval: 1.0 / 60.0, target: springDriver,
                                  selector: #selector(FrameSpringTarget.tick(_:)), userInfo: nil, repeats: true)
                RunLoop.main.add(timer, forMode: .common)
                springTimer = timer
            }
        }
    }

    private func advanceSpring(fallbackDt: TimeInterval) {
        guard let target = springTarget else {
            stopSpring()
            return
        }
        let now = CACurrentMediaTime()
        let rawDt = now - springLastTime
        springLastTime = now
        let dt = min(max(CGFloat(rawDt > 0 ? rawDt : fallbackDt), 1.0 / 240.0), 1.0 / 20.0)
        let omega = springOmega
        let decay = exp(-omega * dt)

        func advance(_ value: CGFloat, _ velocity: CGFloat, _ goal: CGFloat) -> (CGFloat, CGFloat) {
            let delta = value - goal
            let coeff = velocity + omega * delta
            let nextDelta = (delta + coeff * dt) * decay
            let nextVelocity = (velocity - coeff * omega * dt) * decay
            return (goal + nextDelta, nextVelocity)
        }

        let current = springCurrent ?? frame
        let (nx, vx) = advance(current.minX, springVelocity.x, target.minX)
        let (ny, vy) = advance(current.minY, springVelocity.y, target.minY)
        let (nw, vw) = advance(current.width, springVelocity.w, target.width)
        let (nh, vh) = advance(current.height, springVelocity.h, target.height)
        let next = NSRect(x: nx, y: ny, width: max(1, nw), height: max(1, nh))
        springCurrent = next
        springVelocity = (vx, vy, vw, vh)

        let settled = abs(nx - target.minX) < 0.25 && abs(ny - target.minY) < 0.25
            && abs(nw - target.width) < 0.25 && abs(nh - target.height) < 0.25
            && abs(vx) < 2 && abs(vy) < 2 && abs(vw) < 2 && abs(vh) < 2

        if settled {
            let completion = springCompletion
            let sizeChanged = target.size != springPreviousSize
            stopSpring()
            setFrame(target, display: true)
            if sizeChanged {
                invalidateShadow()
            }
            completion?()
            return
        }

        let prevDisplayed = frame
        let sizeChanged = abs(next.width - prevDisplayed.width) > 0.1 || abs(next.height - prevDisplayed.height) > 0.1
        setFrame(next, display: true)
        if sizeChanged {
            invalidateShadow()
        }
    }

    private func stopSpring() {
        if #available(macOS 14.0, *) {
            (springLink as? CADisplayLink)?.invalidate()
        }
        springTimer?.invalidate()
        springTimer = nil
        springLink = nil
        springCurrent = nil
        springTarget = nil
        springLastTime = 0
        springVelocity = (0, 0, 0, 0)
        springCompletion = nil
    }

    private func applyImmediateFrame(_ target: NSRect) {
        stopSpring()
        let sizeChanged = target.size != frame.size
        setFrame(target, display: true)
        if sizeChanged {
            invalidateShadow()
        }
    }

    func handlePinch(began: Bool, scaleFactor: CGFloat, ended: Bool, at screenPoint: NSPoint) {
        guard mode == .floating, !isDragging, !ignoresMouseEvents else {
            pinchSession = nil
            return
        }
        if ended, pinchSession == nil, !began {
            return
        }
        if began || pinchSession == nil {
            stopSpring()
            orderFrontRegardless()
            let current = frame
            let baseSize = aspectAlignedSize(for: current.size)
            let anchorFrac = NSPoint(
                x: (screenPoint.x - current.minX) / max(current.width, 1),
                y: (screenPoint.y - current.minY) / max(current.height, 1)
            )
            pinchSession = PinchSession(
                baseSize: baseSize,
                anchorPoint: screenPoint,
                anchorFrac: anchorFrac,
                scale: 1
            )
        }
        if scaleFactor > 0, scaleFactor != 1, var session = pinchSession {
            let minSide: CGFloat = 40
            let maxSide = screenFrame.width * 3
            let baseShort = max(min(session.baseSize.width, session.baseSize.height), 1)
            let baseLong = max(max(session.baseSize.width, session.baseSize.height), 1)
            let minScale = min(1, minSide / baseShort)
            let maxScale = max(1, maxSide / baseLong)
            session.scale = min(max(session.scale * scaleFactor, minScale), maxScale)
            pinchSession = session
            let targetWidth = session.baseSize.width * session.scale
            let targetHeight = session.baseSize.height * session.scale
            let raw = NSRect(
                x: session.anchorPoint.x - session.anchorFrac.x * targetWidth,
                y: session.anchorPoint.y - session.anchorFrac.y * targetHeight,
                width: targetWidth,
                height: targetHeight
            )
            let target = clampVisibleDuringZoom(raw)
            setFrame(target, display: true)
            invalidateShadow()
        }
        if ended {
            pinchSession = nil
            restoreFrame = frame
            invalidateShadow()
        }
    }

    func zoomFromCenter(by factor: CGFloat) {
        zoom(by: factor, around: NSPoint(x: frame.midX, y: frame.midY), animated: true)
    }

    func resetSize() {
        guard fullSize.width > 0 else { return }
        let target = Self.clampOnScreen(NSRect(x: frame.midX - fullSize.width / 2, y: frame.midY - fullSize.height / 2,
                                               width: fullSize.width, height: fullSize.height))
        restoreFrame = target
        animateFrame(to: target, duration: 0.18)
    }

    func zoom(by factor: CGFloat, around screenPoint: NSPoint, animated: Bool = false) {
        guard mode == .floating, factor > 0 else { return }
        let minSide: CGFloat = 40
        let maxSide = screenFrame.width * 3
        let baseSize = aspectAlignedSize(for: frame.size)
        var f = factor
        let shortSide = min(baseSize.width, baseSize.height)
        let longSide = max(baseSize.width, baseSize.height)
        if shortSide * f < minSide { f = minSide / shortSide }
        if longSide * f > maxSide { f = maxSide / longSide }
        let targetWidth = baseSize.width * f
        let targetHeight = baseSize.height * f
        let anchorFracX = (screenPoint.x - frame.minX) / max(frame.width, 1)
        let anchorFracY = (screenPoint.y - frame.minY) / max(frame.height, 1)
        let raw = NSRect(x: screenPoint.x - anchorFracX * targetWidth,
                         y: screenPoint.y - anchorFracY * targetHeight,
                         width: targetWidth,
                         height: targetHeight)
        let target = clampVisibleDuringZoom(raw)
        restoreFrame = target
        if animated {
            animateFrame(to: target, duration: 0.18)
        } else {
            stopSpring()
            setFrame(target, display: true)
            invalidateShadow()
        }
    }

    private func aspectAlignedSize(for size: NSSize) -> NSSize {
        guard fullSize.width > 0, fullSize.height > 0 else { return size }
        let aspect = fullSize.width / fullSize.height
        if fullSize.width >= fullSize.height {
            return NSSize(width: size.width, height: size.width / aspect)
        }
        return NSSize(width: size.height * aspect, height: size.height)
    }

    private func clampVisibleDuringZoom(_ rect: NSRect) -> NSRect {
        let targetScreen = Self.screen(containing: NSPoint(x: rect.midX, y: rect.midY)) ?? screen ?? NSScreen.main
        guard let visible = targetScreen?.visibleFrame else { return rect }
        let marginX = min(40, rect.width)
        let marginY = min(40, rect.height)
        var r = rect
        r.origin.x = min(max(r.minX, visible.minX - r.width + marginX), visible.maxX - marginX)
        r.origin.y = min(max(r.minY, visible.minY - r.height + marginY), visible.maxY - marginY)
        return r
    }

    private static func miniSize(for item: ClipboardItem, within size: NSSize) -> NSSize {
        let box = PreviewWindow.miniSize(for: item)
        guard size.width > 0, size.height > 0 else { return box }
        let scale = min(box.width / size.width, 1)
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    private static func clampOnScreen(_ rect: NSRect) -> NSRect {
        guard let screen = screen(containing: NSPoint(x: rect.midX, y: rect.midY)) else { return rect }
        let visible = screen.visibleFrame
        var r = rect
        r.origin.x = min(max(r.minX, visible.minX), max(visible.minX, visible.maxX - r.width))
        r.origin.y = min(max(r.minY, visible.minY), max(visible.minY, visible.maxY - r.height))
        return r
    }

    private static func screen(containing point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }
}

@MainActor
private final class PinView: SquircleMaskView, NSDraggingSource {
    private let image: DecodedImage
    private let item: ClipboardItem

    init(image: DecodedImage, item: ClipboardItem) {
        self.image = image
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layer?.contentsGravity = .resize
        if let surface = image.surface {
            layer?.contents = surface.surface
        } else {
            layer?.contents = image.image
        }
    }

    required init?(coder: NSCoder) { nil }

    private var pin: PinWindow? { window as? PinWindow }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        guard let pin else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        addMenuItem(to: menu, title: "复制图片", symbol: "photo") { [weak self] in self?.copyImage() }
        menu.addItem(.separator())
        let floating = !pin.isDocked
        addMenuItem(to: menu, title: "放大", symbol: "plus.magnifyingglass", enabled: floating) { pin.zoomFromCenter(by: 1.25) }
        addMenuItem(to: menu, title: "缩小", symbol: "minus.magnifyingglass", enabled: floating) { pin.zoomFromCenter(by: 0.8) }
        addMenuItem(to: menu, title: "原始大小", symbol: "1.magnifyingglass", enabled: floating) { pin.resetSize() }
        menu.addItem(.separator())
        if pin.isDocked {
            addMenuItem(to: menu, title: "展开钉图", symbol: "arrow.up.left.and.arrow.down.right") { pin.expand() }
        } else {
            let right = pin.frame.midX > (pin.screen?.frame.midX ?? 0)
            let targetEdge: PinWindow.Edge = right ? .right : .left
            let shared = pin.screen.map { PinWindow.isSharedEdge(targetEdge, on: $0) } ?? false
            addMenuItem(to: menu, title: "贴边", symbol: "rectangle.righthalf.inset.filled.arrow.right", enabled: !shared) {
                pin.dock(to: targetEdge, restoring: pin.frame, pointer: self.screenPoint(event))
            }
        }
        menu.addItem(.separator())
        addMenuItem(to: menu, title: "关闭钉图", symbol: "xmark") { pin.destroy() }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func addMenuItem(to menu: NSMenu, title: String, symbol: String, enabled: Bool = true,
                             action: @escaping () -> Void) {
        let handler = ContextMenuItemTarget(action)
        let entry = NSMenuItem(title: title, action: #selector(ContextMenuItemTarget.invoke(_:)), keyEquivalent: "")
        entry.target = handler
        entry.representedObject = handler
        entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        entry.isEnabled = enabled
        menu.addItem(entry)
    }

    private func copyImage() {
        do {
            let url = try materializeDragFile()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .fileURL)
        } catch {
            errorLog("Pin: failed to copy image for entry \(item.id): \(error)")
        }
    }

    private func materializeDragFile() throws -> URL {
        let url = try ClipboardDragProvider.temporaryImageURL(entryId: item.id)
        if let pinFile = pin?.pinFileURL, FileManager.default.fileExists(atPath: pinFile.path) {
            try FileManager.default.copyItem(at: pinFile, to: url)
            return url
        }
        guard let data = item.imageData else {
            throw NSError(domain: "CopyAttach.Pin", code: 1)
        }
        try data.write(to: url, options: .atomic)
        return url
    }

    private func screenPoint(_ event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    private var dragOrigin: NSPoint = .zero
    private var lastX: CGFloat = 0
    private var direction: CGFloat = 0
    private var runStartX: CGFloat = 0
    private var reversals: [TimeInterval] = []
    private var didMove = false
    private var draggingOut = false

    override func mouseDown(with event: NSEvent) {
        dragOrigin = screenPoint(event)
        lastX = dragOrigin.x
        runStartX = dragOrigin.x
        direction = 0
        reversals = []
        didMove = false
        draggingOut = false
        pin?.beginDrag(at: dragOrigin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !draggingOut, let pin else { return }
        let p = screenPoint(event)
        if !didMove {
            guard hypot(p.x - dragOrigin.x, p.y - dragOrigin.y) >= 3 else { return }
            didMove = true
        }
        pin.drag(to: p)
        let dx = p.x - lastX
        lastX = p.x
        guard abs(dx) > 0.5 else { return }
        let dir: CGFloat = dx > 0 ? 1 : -1
        if dir != direction {
            if direction != 0, abs(p.x - runStartX) >= 12 {
                reversals.append(event.timestamp)
            }
            direction = dir
            runStartX = p.x
        }
        reversals.removeAll { event.timestamp - $0 > 0.8 }
        if reversals.count >= 4 {
            beginDragOut(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !draggingOut, let pin else { return }
        if didMove {
            pin.endDrag(at: screenPoint(event))
        } else {
            pin.cancelDrag()
            if event.clickCount == 2 {
                pin.destroy()
            } else if pin.isDocked {
                pin.expand()
            }
        }
    }

    private func beginDragOut(with event: NSEvent) {
        let url: URL
        do {
            url = try materializeDragFile()
        } catch {
            errorLog("Pin: failed to materialize drag image for entry \(item.id): \(error)")
            return
        }
        draggingOut = true
        let board = NSPasteboardItem()
        board.setString(url.absoluteString, forType: .fileURL)
        let dragging = NSDraggingItem(pasteboardWriter: board)
        let thumbSide: CGFloat = 120
        let fit = min(1, thumbSide / max(bounds.width, bounds.height))
        let size = NSSize(width: bounds.width * fit, height: bounds.height * fit)
        let local = convert(event.locationInWindow, from: nil)
        dragging.setDraggingFrame(NSRect(x: local.x - size.width / 2, y: local.y - size.height / 2,
                                         width: size.width, height: size.height),
                                  contents: layer?.contents)
        pin?.fadeOutForDrag()
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    nonisolated func draggingSession(_ session: NSDraggingSession,
                                     sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                                     operation: NSDragOperation) {
        MainActor.assumeIsolated {
            if operation.isEmpty {
                pin?.restoreAfterCancelledDrag()
            } else {
                pin?.remove()
            }
        }
    }

    private var swipeX: CGFloat = 0
    private var swipeY: CGFloat = 0
    private var swipeDone = false

    override func scrollWheel(with event: NSEvent) {
        guard let pin, !pin.isPinching else { return }
        if event.phase == [] && event.momentumPhase == [] {
            pin.zoom(by: pow(1.01, event.scrollingDeltaY), around: screenPoint(event))
            return
        }
        guard event.momentumPhase == [] else { return }
        if event.phase == .began {
            swipeX = 0
            swipeY = 0
            swipeDone = false
        }
        let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        swipeX += event.scrollingDeltaX * sign
        swipeY += event.scrollingDeltaY * sign
        guard !swipeDone else { return }
        if abs(swipeX) >= 60, abs(swipeX) >= abs(swipeY) * 1.5 {
            swipeDone = true
            guard !pin.isDocked else { return }
            pin.dock(to: swipeX > 0 ? .right : .left, restoring: pin.frame, pointer: screenPoint(event))
        } else if abs(swipeY) > abs(swipeX) * 1.5, abs(swipeY) > 4 {
            pin.zoom(by: pow(1.01, -event.scrollingDeltaY * sign), around: screenPoint(event))
        }
    }

    override func magnify(with event: NSEvent) {
        guard !PinPinchEventTap.shared.isActive, let pin else { return }
        let phase = event.phase
        guard phase != .mayBegin else { return }
        pin.handlePinch(
            began: phase == .began,
            scaleFactor: max(0.2, 1.0 + event.magnification),
            ended: phase == .ended || phase == .cancelled,
            at: screenPoint(event)
        )
    }
}
