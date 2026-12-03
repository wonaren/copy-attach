import AppKit

@MainActor
final class PinWindow: NSPanel {
    enum Edge { case left, right }

    private enum Mode { case floating, docked, peeked }

    private static var open: Set<PinWindow> = []
    private static var byEntry: [Int: PinWindow] = [:]
    private static let peekLinger: CGFloat = 40
    private static let growRamp: CGFloat = 180
    private static let undockDistance: CGFloat = 28
    private static let slideCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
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
        }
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
    private var dragScreen: NSScreen?
    private var isDragging = false
    private var isLeavingDock = false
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
    }

    override var canBecomeKey: Bool { false }

    var isDocked: Bool { mode != .floating }

    private func appear() {
        let target = frame
        let duration = ReduceMotion.duration(0.2)
        guard duration > 0 else { return }
        alphaValue = 0
        let shrunk = NSRect(x: target.midX - target.width * 0.47,
                            y: target.midY - target.height * 0.47,
                            width: target.width * 0.94,
                            height: target.height * 0.94)
        setFrame(shrunk, display: true)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().alphaValue = 1
            self.animator().setFrame(target, display: true)
        }
        invalidateShadow()
    }

    func destroy() {
        Self.byEntry[entryId] = nil
        let duration = ReduceMotion.duration(0.15)
        ignoresMouseEvents = true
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
        ignoresMouseEvents = true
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
        ignoresMouseEvents = false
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
        stopHoverMonitor()
        dock?.remove(self)
        dock = nil
        close()
        Self.open.remove(self)
        if Self.byEntry[entryId] === self { Self.byEntry[entryId] = nil }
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
        isDragging = true
        isLeavingDock = mode != .floating
        dragFullSize = mode == .floating ? frame.size : restoreFrame.size
        dragAnchor = NSPoint(x: (point.x - frame.minX) / max(frame.width, 1),
                             y: (point.y - frame.minY) / max(frame.height, 1))
        dragScreen = Self.screen(containing: point)
    }

    func cancelDrag() {
        isDragging = false
    }

    func drag(to point: NSPoint) {
        dragScreen = Self.screen(containing: point)
        if isLeavingDock, let dock, !dock.members.isEmpty {
            let edgeX = edge == .right ? dock.screen.frame.maxX : dock.screen.frame.minX
            if abs(point.x - edgeX) < Self.undockDistance {
                dock.move(self, to: point.y)
                setFrame(dock.dragFrame(for: self, at: point.y), display: true)
                invalidateShadow()
                return
            }
            isLeavingDock = false
            dragFullSize = restoreFrame.size
            self.dock = nil
            dock.remove(self)
        }
        setFrame(dragFrame(at: point), display: true)
        invalidateShadow()
    }

    func endDrag(at point: NSPoint) {
        isDragging = false
        if isLeavingDock, let dock {
            isLeavingDock = false
            dock.move(self, to: point.y)
            animateFrame(to: dock.earFrame(for: self), duration: 0.14, timing: Self.slideCurve)
            return
        }
        let full = NSRect(x: point.x - dragAnchor.x * dragFullSize.width,
                          y: point.y - dragAnchor.y * dragFullSize.height,
                          width: dragFullSize.width,
                          height: dragFullSize.height)
        let targetEdge = nearestEdge(to: point)
        if edgeProgress(at: point) >= 0.6, canDockAtEdge(targetEdge) {
            dock(to: targetEdge, restoring: full, pointer: point)
        } else {
            mode = .floating
            peekArmed = true
            restoreFrame = Self.clampOnScreen(full)
            animateFrame(to: restoreFrame, duration: 0.18)
        }
    }

    private func dragFrame(at point: NSPoint) -> NSRect {
        let t = 1 - edgeProgress(at: point)
        let from = dragFullSize
        let width = miniSize.width + (from.width - miniSize.width) * t
        let height = miniSize.height + (from.height - miniSize.height) * t
        return NSRect(x: point.x - dragAnchor.x * width,
                      y: point.y - dragAnchor.y * height,
                      width: width, height: height)
    }

    private func edgeProgress(at point: NSPoint) -> CGFloat {
        let screen = (dragScreen ?? hostScreen ?? NSScreen.main)?.frame ?? .zero
        let distance = min(abs(point.x - screen.minX), abs(screen.maxX - point.x))
        return max(0, min(1, 1 - distance / Self.growRamp))
    }

    private func nearestEdge(to point: NSPoint) -> Edge {
        let screen = (dragScreen ?? hostScreen ?? NSScreen.main)?.frame ?? .zero
        return abs(point.x - screen.minX) < abs(screen.maxX - point.x) ? .left : .right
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

    private func canDockAtEdge(_ edge: Edge) -> Bool {
        guard let screen = dragScreen ?? hostScreen ?? NSScreen.main else { return true }
        return !Self.isSharedEdge(edge, on: screen)
    }

    func dock(to newEdge: Edge, restoring: NSRect, pointer: NSPoint) {
        if let screen = Self.screen(containing: NSPoint(x: restoring.midX, y: restoring.midY)),
           Self.isSharedEdge(newEdge, on: screen) { return }
        restoreFrame = Self.clampOnScreen(restoring)
        edge = newEdge
        let screen = Self.screen(containing: NSPoint(x: restoreFrame.midX, y: restoreFrame.midY))
            ?? NSScreen.main ?? NSScreen.screens[0]
        hostScreen = screen
        mode = .docked
        let column = PinDock.dock(for: screen, edge: newEdge)
        dock = column
        column.insert(self, near: pointer.y)
        peekArmed = false
        dockAnchor = pointer
        startHoverMonitor()
        animateFrame(to: column.earFrame(for: self), duration: 0.22, timing: Self.slideCurve)
    }

    func applyDockFrame(_ target: NSRect, animated: Bool) {
        if mode == .peeked {
            mode = .docked
        }
        if hoverMonitor == nil {
            startHoverMonitor()
        }
        if animated {
            animateFrame(to: target, duration: 0.18, timing: Self.slideCurve)
        } else {
            setFrame(target, display: true)
            invalidateShadow()
        }
    }

    func collapseToEar() {
        guard mode == .peeked, let dock else { return }
        mode = .docked
        animateFrame(to: dock.earFrame(for: self), duration: 0.14, timing: Self.slideCurve)
    }

    func expand() {
        guard mode != .floating else { return }
        mode = .floating
        peekArmed = true
        stopHoverMonitor()
        dock?.remove(self)
        dock = nil
        restoreFrame = Self.clampOnScreen(restoreFrame)
        animateFrame(to: restoreFrame, duration: 0.24)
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
        guard !isDragging else { return }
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
            animateFrame(to: dock.peekFrame(for: self), duration: 0.16, timing: Self.slideCurve)
        case .peeked:
            guard !holdZone.contains(pointer), let dock else { return }
            mode = .docked
            peekArmed = true
            animateFrame(to: dock.earFrame(for: self), duration: 0.18, timing: Self.slideCurve)
        }
    }

    private var triggerZone: NSRect {
        guard let dock else { return frame }
        let ear = dock.earFrame(for: self)
        let screen = dock.screen.frame
        let left = min(ear.minX, screen.maxX - Self.peekLinger)
        let right = max(ear.maxX, screen.minX + Self.peekLinger)
        return NSRect(x: left - Self.peekLinger, y: ear.minY - Self.peekLinger,
                      width: right - left + Self.peekLinger * 2, height: ear.height + Self.peekLinger * 2)
    }

    private var holdZone: NSRect {
        guard let dock else { return frame }
        let peek = dock.peekFrame(for: self)
        let screen = dock.screen.frame
        let left = min(peek.minX, screen.maxX - Self.peekLinger)
        let right = max(peek.maxX, screen.minX + Self.peekLinger)
        return NSRect(x: left - Self.peekLinger, y: peek.minY - Self.peekLinger,
                      width: right - left + Self.peekLinger * 2, height: peek.height + Self.peekLinger * 2)
    }

    private var screenFrame: NSRect {
        (hostScreen ?? screen ?? NSScreen.main)?.frame ?? frame
    }



    private func animateFrame(to target: NSRect, duration: TimeInterval,
                              timing: CAMediaTimingFunction = CAMediaTimingFunction(name: .easeOut),
                              completion: (@MainActor @Sendable () -> Void)? = nil) {
        let duration = ReduceMotion.duration(duration)
        guard duration > 0, target != frame else {
            setFrame(target, display: true)
            invalidateShadow()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = timing
            self.animator().setFrame(target, display: true)
        }, completionHandler: { MainActor.assumeIsolated { completion?() } })
        invalidateShadow()
    }

    func zoomFromCenter(by factor: CGFloat) {
        zoom(by: factor, around: NSPoint(x: frame.midX, y: frame.midY), animated: true)
    }

    func resetSize() {
        guard fullSize.width > 0 else { return }
        let target = NSRect(x: frame.midX - fullSize.width / 2, y: frame.midY - fullSize.height / 2,
                            width: fullSize.width, height: fullSize.height)
        animateFrame(to: target, duration: 0.18)
    }

    func zoom(by factor: CGFloat, around screenPoint: NSPoint, animated: Bool = false) {
        guard mode == .floating, factor > 0 else { return }
        let minSide: CGFloat = 40
        let maxSide = screenFrame.width * 3
        var f = factor
        let shortSide = min(frame.width, frame.height)
        let longSide = max(frame.width, frame.height)
        if shortSide * f < minSide { f = minSide / shortSide }
        if longSide * f > maxSide { f = maxSide / longSide }
        let target = NSRect(x: screenPoint.x - (screenPoint.x - frame.minX) * f,
                            y: screenPoint.y - (screenPoint.y - frame.minY) * f,
                            width: frame.width * f,
                            height: frame.height * f)
        if animated {
            animateFrame(to: target, duration: 0.18)
        } else {
            setFrame(target, display: true)
            invalidateShadow()
        }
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
        guard let pin else { return }
        if !didMove { pin.cancelDrag() }
        if event.clickCount == 2 {
            pin.destroy()
        } else if didMove, !draggingOut {
            pin.endDrag(at: screenPoint(event))
        } else if !didMove, pin.isDocked {
            pin.expand()
        }
    }

    private func beginDragOut(with event: NSEvent) {
        let url: URL
        do {
            url = try materializeDragFile()
        } catch {
            errorLog("Pin: failed to materialize drag image for entry \(item.id): \(error)")
            pin?.cancelDrag()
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
        guard let pin else { return }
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
        pin?.zoom(by: 1 + event.magnification, around: screenPoint(event))
    }
}
