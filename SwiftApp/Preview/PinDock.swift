import AppKit

@MainActor
final class PinDock {
    static let gap: CGFloat = 6
    static let margin: CGFloat = 8
    static let peekGap: CGFloat = 10
    static let earWidth: CGFloat = 16

    private struct Key: Hashable {
        let display: CGDirectDisplayID
        let edge: PinWindow.Edge
    }

    private static var docks: [Key: PinDock] = [:]

    static func dock(for screen: NSScreen, edge: PinWindow.Edge) -> PinDock {
        let key = Key(display: displayID(of: screen), edge: edge)
        if let dock = docks[key] { return dock }
        let dock = PinDock(screen: screen, edge: edge)
        docks[key] = dock
        return dock
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private static var screenObserver: NSObjectProtocol?

    static func observeScreenChanges() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { rebuildDocks() }
        }
    }

    private static func rebuildDocks() {
        for (key, dock) in docks {
            if let current = NSScreen.screens.first(where: { displayID(of: $0) == key.display }) {
                if current !== dock.screen {
                    dock.screen = current
                }
                dock.relayout(animated: true)
            } else {
                let members = dock.members
                for pin in members {
                    pin.expand()
                }
                if members.isEmpty {
                    docks[key] = nil
                }
            }
        }
    }

    var screen: NSScreen
    let edge: PinWindow.Edge
    private(set) var members: [PinWindow] = []
    private(set) var scale: CGFloat = 1
    private var topY: CGFloat = 0
    private var placed = false

    private init(screen: NSScreen, edge: PinWindow.Edge) {
        self.screen = screen
        self.edge = edge
    }

    func insert(_ pin: PinWindow, near y: CGFloat) {
        guard !members.contains(pin) else { return }
        members.insert(pin, at: index(for: y))
        if !placed {
            topY = y + pin.miniSize.height / 2
            placed = true
        }
        relayout(animated: true)
    }

    func remove(_ pin: PinWindow) {
        guard let index = members.firstIndex(of: pin) else { return }
        members.remove(at: index)
        if members.isEmpty {
            placed = false
            scale = 1
            return
        }
        relayout(animated: true)
    }

    func move(_ pin: PinWindow, to y: CGFloat) {
        guard let current = members.firstIndex(of: pin) else { return }
        let target = index(for: y, excluding: pin)
        guard target != current else { return }
        members.remove(at: current)
        members.insert(pin, at: min(target, members.count))
        relayout(animated: true, skip: pin)
    }

    func earFrame(for pin: PinWindow) -> NSRect {
        guard members.contains(pin) else { return pin.frame }
        var cursor = topY
        for member in members {
            let width = member.miniSize.width * scale
            let height = member.miniSize.height * scale
            let frame = NSRect(x: edgeX(width: width), y: cursor - height, width: width, height: height)
            if member === pin { return frame }
            cursor -= height + Self.gap
        }
        return pin.frame
    }

    func dragFrame(for pin: PinWindow, at y: CGFloat) -> NSRect {
        let width = pin.miniSize.width * scale
        let height = pin.miniSize.height * scale
        return NSRect(x: edgeX(width: width), y: y - height / 2, width: width, height: height)
    }

    func peekFrame(for pin: PinWindow) -> NSRect {
        let ear = earFrame(for: pin)
        let x = edge == .right
            ? screen.visibleFrame.maxX - Self.peekGap - ear.width
            : screen.visibleFrame.minX + Self.peekGap
        return NSRect(x: x, y: ear.minY, width: ear.width, height: ear.height)
    }

    func collapsePeers(except pin: PinWindow) {
        for member in members where member !== pin {
            member.collapseToEar()
        }
    }

    private func edgeX(width: CGFloat) -> CGFloat {
        edge == .right ? screen.visibleFrame.maxX - Self.earWidth : screen.visibleFrame.minX - width + Self.earWidth
    }

    private func index(for y: CGFloat, excluding pin: PinWindow? = nil) -> Int {
        var index = 0
        for member in members where member !== pin {
            if y < member.frame.midY { break }
            index += 1
        }
        return index
    }

    private func relayout(animated: Bool, skip: PinWindow? = nil) {
        guard !members.isEmpty else { return }
        let gaps = Self.gap * CGFloat(members.count - 1)
        let natural = members.reduce(0) { $0 + $1.miniSize.height }
        let available = screen.visibleFrame.height - Self.margin * 2
        scale = natural + gaps > available ? max(0.1, (available - gaps) / max(natural, 1)) : 1
        let total = natural * scale + gaps
        topY = min(max(topY, screen.visibleFrame.minY + Self.margin + total), screen.visibleFrame.maxY - Self.margin)
        var cursor = topY
        for member in members {
            let width = member.miniSize.width * scale
            let height = member.miniSize.height * scale
            let frame = NSRect(x: edgeX(width: width), y: cursor - height, width: width, height: height)
            cursor -= height + Self.gap
            if member !== skip {
                member.applyDockFrame(frame, animated: animated)
            }
        }
    }
}
