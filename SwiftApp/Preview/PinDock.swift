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

    private struct Entry {
        let pin: PinWindow
        var centerY: CGFloat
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
                dock.recomputeScale()
                dock.settleAndRelayout(animated: true)
            } else {
                let currentMembers = dock.members
                for pin in currentMembers {
                    pin.expand()
                }
                if dock.entries.isEmpty {
                    docks[key] = nil
                }
            }
        }
    }

    var screen: NSScreen
    let edge: PinWindow.Edge
    private var entries: [Entry] = []
    private(set) var scale: CGFloat = 1

    var members: [PinWindow] {
        entries.map(\.pin)
    }

    private init(screen: NSScreen, edge: PinWindow.Edge) {
        self.screen = screen
        self.edge = edge
    }

    private var minBound: CGFloat {
        screen.visibleFrame.minY + Self.margin
    }

    private var maxBound: CGFloat {
        screen.visibleFrame.maxY - Self.margin
    }

    func insert(_ pin: PinWindow, near y: CGFloat) {
        guard !entries.contains(where: { $0.pin === pin }) else { return }
        let idx = insertionIndex(for: y)
        entries.insert(Entry(pin: pin, centerY: y), at: idx)
        recomputeScale()
        let desired = entries.map(\.centerY)
        let weights = entries.map { $0.pin === pin ? CGFloat(1) : CGFloat(1000) }
        let resolved = solveCenterYs(desired: desired, weights: weights)
        for i in entries.indices {
            entries[i].centerY = resolved[i]
        }
        applyLayout(resolved, animated: true, skip: pin)
    }

    func remove(_ pin: PinWindow) {
        guard let index = entries.firstIndex(where: { $0.pin === pin }) else { return }
        let removed = entries.remove(at: index)
        if entries.isEmpty {
            scale = 1
            return
        }
        if index > 0, index < entries.count {
            let shift = removed.pin.miniSize.height * scale + Self.gap
            for i in index..<entries.count {
                entries[i].centerY += shift
            }
        }
        recomputeScale()
        settleAndRelayout(animated: true)
    }

    func move(_ pin: PinWindow, to desiredMidY: CGFloat, isPeeked: Bool) -> NSRect {
        guard var current = entries.firstIndex(where: { $0.pin === pin }) else { return pin.frame }
        current = reorderEntry(at: current, desiredMidY: desiredMidY)
        let clampedY = clampedCenterY(for: pin, desiredY: desiredMidY)
        let desired = entries.indices.map { i in
            i == current ? clampedY : entries[i].centerY
        }
        let weights = entries.indices.map { i in
            i == current ? CGFloat(1000) : CGFloat(1)
        }
        let resolved = solveCenterYs(desired: desired, weights: weights)
        applyLayout(resolved, animated: true, skip: pin)
        let width = pin.miniSize.width * scale
        let height = pin.miniSize.height * scale
        let x = isPeeked ? peekX(width: width) : earX(width: width)
        return NSRect(x: x, y: clampedY - height / 2, width: width, height: height)
    }

    func commitMove(_ pin: PinWindow, to desiredMidY: CGFloat) {
        guard var current = entries.firstIndex(where: { $0.pin === pin }) else { return }
        current = reorderEntry(at: current, desiredMidY: desiredMidY)
        let clampedY = clampedCenterY(for: pin, desiredY: desiredMidY)
        entries[current].centerY = clampedY
        let desired = entries.map(\.centerY)
        let weights = entries.indices.map { i in
            i == current ? CGFloat(1000) : CGFloat(1)
        }
        let resolved = solveCenterYs(desired: desired, weights: weights)
        for i in entries.indices {
            entries[i].centerY = resolved[i]
        }
        applyLayout(resolved, animated: true, skip: pin)
    }

    func earFrame(for pin: PinWindow) -> NSRect {
        guard let entry = entries.first(where: { $0.pin === pin }) else { return pin.frame }
        return frameForEntry(pin: pin, centerY: entry.centerY, peeked: false)
    }

    func peekFrame(for pin: PinWindow) -> NSRect {
        guard let entry = entries.first(where: { $0.pin === pin }) else { return pin.frame }
        return frameForEntry(pin: pin, centerY: entry.centerY, peeked: true)
    }

    func collapsePeers(except pin: PinWindow) {
        for entry in entries where entry.pin !== pin {
            entry.pin.collapseToEar()
        }
    }

    func hasHoveredTrigger(except pin: PinWindow, at point: NSPoint) -> Bool {
        entries.contains { $0.pin !== pin && $0.pin.containsTrigger(point) }
    }

    func earX(width: CGFloat) -> CGFloat {
        edge == .right ? screen.visibleFrame.maxX - Self.earWidth : screen.visibleFrame.minX - width + Self.earWidth
    }

    func peekX(width: CGFloat) -> CGFloat {
        edge == .right ? screen.visibleFrame.maxX - Self.peekGap - width : screen.visibleFrame.minX + Self.peekGap
    }

    private func frameForEntry(pin: PinWindow, centerY: CGFloat, peeked: Bool) -> NSRect {
        let width = pin.miniSize.width * scale
        let height = pin.miniSize.height * scale
        let x = peeked ? peekX(width: width) : earX(width: width)
        return NSRect(x: x, y: centerY - height / 2, width: width, height: height)
    }

    private func insertionIndex(for y: CGFloat) -> Int {
        for (i, entry) in entries.enumerated() {
            if y > entry.centerY {
                return i
            }
        }
        return entries.count
    }

    private func reorderEntry(at startIndex: Int, desiredMidY: CGFloat) -> Int {
        var idx = startIndex
        let dragH = entries[idx].pin.miniSize.height * scale
        let midScreen = (minBound + maxBound) / 2
        let lowThreshold = min(minBound + dragH / 2 + 8, midScreen)
        let highThreshold = max(maxBound - dragH / 2 - 8, midScreen)
        let hysteresis: CGFloat = 4

        while idx > 0 {
            let threshold = min(max(entries[idx - 1].centerY, lowThreshold), highThreshold)
            if desiredMidY > threshold + hysteresis {
                entries.swapAt(idx, idx - 1)
                idx -= 1
            } else {
                break
            }
        }

        while idx < entries.count - 1 {
            let threshold = min(max(entries[idx + 1].centerY, lowThreshold), highThreshold)
            if desiredMidY < threshold - hysteresis {
                entries.swapAt(idx, idx + 1)
                idx += 1
            } else {
                break
            }
        }

        return idx
    }

    private func clampedCenterY(for pin: PinWindow, desiredY: CGFloat) -> CGFloat {
        let half = pin.miniSize.height * scale / 2
        let lo = min(minBound + half, (minBound + maxBound) / 2)
        let hi = max(maxBound - half, lo)
        return min(max(desiredY, lo), hi)
    }

    private func recomputeScale() {
        guard !entries.isEmpty else {
            scale = 1
            return
        }
        let gaps = Self.gap * CGFloat(entries.count - 1)
        let natural = entries.reduce(0) { $0 + $1.pin.miniSize.height }
        let available = max(1, maxBound - minBound)
        scale = (natural + gaps > available && natural > 0)
            ? max(0.1, (available - gaps) / natural)
            : 1
    }

    private func settleAndRelayout(animated: Bool) {
        let desired = entries.map(\.centerY)
        let weights = [CGFloat](repeating: 1, count: entries.count)
        let resolved = solveCenterYs(desired: desired, weights: weights)
        for i in entries.indices {
            entries[i].centerY = resolved[i]
        }
        applyLayout(resolved, animated: animated, skip: nil)
    }

    private func applyLayout(_ centerYs: [CGFloat], animated: Bool, skip: PinWindow?) {
        for i in entries.indices {
            let pin = entries[i].pin
            guard pin !== skip else { continue }
            let target = frameForEntry(pin: pin, centerY: centerYs[i], peeked: false)
            pin.applyDockFrame(target, animated: animated)
        }
    }

    private func solveCenterYs(desired: [CGFloat], weights: [CGFloat]) -> [CGFloat] {
        let n = entries.count
        guard n > 0 else { return [] }
        let heights = entries.map { $0.pin.miniSize.height * scale }
        if n == 1 {
            let half = heights[0] / 2
            let lo = min(minBound + half, (minBound + maxBound) / 2)
            let hi = max(maxBound - half, lo)
            return [min(max(desired[0], lo), hi)]
        }

        var offsets = [CGFloat](repeating: 0, count: n)
        for i in 1..<n {
            offsets[i] = offsets[i - 1] + (heights[i - 1] + heights[i]) / 2 + Self.gap
        }

        let uMax = maxBound - heights[0] / 2
        let uMin = min(uMax, minBound + heights[n - 1] / 2 + offsets[n - 1])

        struct Block {
            var sumWU: CGFloat
            var sumW: CGFloat
            var count: Int
            var value: CGFloat { sumWU / max(sumW, 0.0001) }
        }

        var blocks: [Block] = []
        blocks.reserveCapacity(n)
        for i in 0..<n {
            let w = max(weights[i], 0.0001)
            let targetU = min(max(desired[i] + offsets[i], uMin), uMax)
            blocks.append(Block(sumWU: w * targetU, sumW: w, count: 1))
            while blocks.count >= 2 {
                let last = blocks[blocks.count - 1]
                let prev = blocks[blocks.count - 2]
                if prev.value < last.value {
                    blocks.removeLast()
                    blocks[blocks.count - 1].sumWU += last.sumWU
                    blocks[blocks.count - 1].sumW += last.sumW
                    blocks[blocks.count - 1].count += last.count
                } else {
                    break
                }
            }
        }

        var result = [CGFloat](repeating: 0, count: n)
        var idx = 0
        for block in blocks {
            let uVal = min(max(block.value, uMin), uMax)
            for _ in 0..<block.count {
                result[idx] = uVal - offsets[idx]
                idx += 1
            }
        }
        return result
    }
}
