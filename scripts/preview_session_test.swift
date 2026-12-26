import AppKit

private final class DecodeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var blocked: Set<Int64> = []
    private var counts: [Int64: Int] = [:]
    let started = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)

    func block(_ ids: Int64...) {
        lock.withLock { blocked.formUnion(ids) }
    }

    func decode(_ id: Int64) {
        let shouldWait = lock.withLock {
            counts[id, default: 0] += 1
            return blocked.remove(id) != nil
        }
        if shouldWait {
            started.signal()
            precondition(finish.wait(timeout: .now() + 5) == .success)
        }
    }

    func count(_ id: Int64) -> Int {
        lock.withLock { counts[id, default: 0] }
    }

    func waitForStart() async {
        let result = await Task.detached { self.waitUntilStarted() }.value
        precondition(result == .success)
    }

    private func waitUntilStarted() -> DispatchTimeoutResult {
        started.wait(timeout: .now() + 5)
    }
}

private let probe = DecodeProbe()

func clipboard_preview_dims(_ width: Int32, _ height: Int32, _ maxPixel: Int32,
                            _ outWidth: UnsafeMutablePointer<Int32>,
                            _ outHeight: UnsafeMutablePointer<Int32>) -> Int32 {
    outWidth.pointee = width
    outHeight.pointee = height
    return 1
}

func clipboard_decode_preview_into(_ id: Int64, _ maxPixel: Int32,
                                   _ pixels: UnsafeMutablePointer<UInt8>, _ count: Int32, _ stride: Int32,
                                   _ width: UnsafeMutablePointer<Int32>, _ height: UnsafeMutablePointer<Int32>,
                                   _ isGif: UnsafeMutablePointer<Int32>) -> Int32 {
    probe.decode(id)
    width.pointee = 1
    height.pointee = 1
    isGif.pointee = 0
    return 1
}

enum ClipboardBackend {
    static func getImageFullByDbId(_ id: Int) -> Data? { nil }
}

@main
struct PreviewSessionTest {
    @MainActor
    static func load(_ id: Int) async -> DecodedImage? {
        await ImageDecode.previewImageAsync(dbId: id, sourceWidth: 1, sourceHeight: 1, maxPixel: 800)
    }

    @MainActor
    static func main() async {
        for round in 0..<8 {
            let id = 100 + round * 10
            let pin = ImageDecode.beginPreviewSession()
            let drag = ImageDecode.beginPreviewSession()
            probe.block(Int64(id))
            let pending = Task { await load(id) }
            await probe.waitForStart()
            ImageDecode.endPreviewSession(drag)
            probe.finish.signal()
            let first = await pending.value
            let cached = await load(id)
            precondition(first != nil && first === cached)
            precondition(probe.count(Int64(id)) == 1)
            ImageDecode.endPreviewSession(pin)
            let closed = await load(id)
            precondition(closed == nil && probe.count(Int64(id)) == 1)
            let reopenedSession = ImageDecode.beginPreviewSession()
            let reopened = await load(id)
            precondition(reopened != nil && reopened !== first)
            precondition(probe.count(Int64(id)) == 2)
            ImageDecode.endPreviewSession(reopenedSession)

            let oldSession = ImageDecode.beginPreviewSession()
            probe.block(Int64(id + 1), Int64(id + 2))
            let oldA = Task { await load(id + 1) }
            let oldB = Task { await load(id + 2) }
            await probe.waitForStart()
            await probe.waitForStart()
            var queuedStarted = false
            let queued = Task {
                queuedStarted = true
                return await load(id + 3)
            }
            while !queuedStarted { await Task.yield() }
            ImageDecode.endPreviewSession(oldSession)
            let currentSession = ImageDecode.beginPreviewSession()
            probe.finish.signal()
            probe.finish.signal()
            let staleA = await oldA.value
            let staleB = await oldB.value
            let staleQueued = await queued.value
            precondition(staleA == nil && staleB == nil && staleQueued == nil)
            precondition(probe.count(Int64(id + 3)) == 0)
            let current = await load(id + 1)
            precondition(current != nil && probe.count(Int64(id + 1)) == 2)
            ImageDecode.endPreviewSession(currentSession)

            let cancelSession = ImageDecode.beginPreviewSession()
            probe.block(Int64(id + 4))
            let cancelled = Task { await load(id + 4) }
            await probe.waitForStart()
            cancelled.cancel()
            probe.finish.signal()
            let discarded = await cancelled.value
            precondition(discarded == nil)
            let retried = await load(id + 4)
            precondition(retried != nil && probe.count(Int64(id + 4)) == 2)
            let syncHit = ImageDecode.cachedPreviewImage(dbId: id + 4, maxPixel: 800)
            precondition(syncHit != nil && syncHit === retried)
            let preHit = await ImageDecode.predecodeImage(dbId: id + 4, sourceWidth: 1, sourceHeight: 1, maxPixel: 800)
            precondition(preHit != nil && preHit === retried && probe.count(Int64(id + 4)) == 2)
            let preMiss = await ImageDecode.predecodeImage(dbId: id + 5, sourceWidth: 1, sourceHeight: 1, maxPixel: 800, maxWaitNs: 500_000_000)
            precondition(preMiss != nil && ImageDecode.cachedPreviewImage(dbId: id + 5, maxPixel: 800) === preMiss)
            probe.block(Int64(id + 6))
            let timedOut = await ImageDecode.predecodeImage(dbId: id + 6, sourceWidth: 1, sourceHeight: 1, maxPixel: 800, maxWaitNs: 20_000_000)
            precondition(timedOut == nil)
            await probe.waitForStart()
            probe.finish.signal()
            ImageDecode.endPreviewSession(cancelSession)
            precondition(ImageDecode.cachedPreviewImage(dbId: id + 4, maxPixel: 800) == nil)
        }
        print("PASS: 8 rounds of overlapping owners, session eviction, stale completion, predecode and cancellation")
    }
}
