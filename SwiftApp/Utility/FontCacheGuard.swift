import Darwin
import Foundation

enum FontCacheGuard {
    static let maxBytes = 64 * 1024

    private typealias GetLocalCacheFn = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetMaxSizeFn = @convention(c) (UnsafeMutableRawPointer, Int) -> Void
    private typealias GetMaxSizeFn = @convention(c) (UnsafeMutableRawPointer) -> Int

    @discardableResult
    static func applyCap(maxBytes: Int = FontCacheGuard.maxBytes) -> Bool {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
            errorLog("FontCacheGuard: dlopen CoreGraphics failed")
            return false
        }
        guard let getSym = dlsym(handle, "CGFontCacheGetLocalCache"),
              let setSym = dlsym(handle, "CGFontCacheSetMaxSize") else {
            errorLog("FontCacheGuard: CGFontCache symbols unavailable")
            return false
        }
        let getLocal = unsafeBitCast(getSym, to: GetLocalCacheFn.self)
        let setMax = unsafeBitCast(setSym, to: SetMaxSizeFn.self)
        guard let cache = getLocal() else {
            errorLog("FontCacheGuard: CGFontCacheGetLocalCache returned nil")
            return false
        }
        setMax(cache, maxBytes)
        if let getMaxSym = dlsym(handle, "CGFontCacheGetMaxSize") {
            let getMax = unsafeBitCast(getMaxSym, to: GetMaxSizeFn.self)
            let actual = getMax(cache)
            if actual != maxBytes {
                errorLog("FontCacheGuard: cap verification failed (want=\(maxBytes), got=\(actual))")
                return false
            }
            debugLog("FontCacheGuard: capped CGFontCache to \(actual) bytes")
        } else {
            debugLog("FontCacheGuard: capped CGFontCache to \(maxBytes) bytes")
        }
        return true
    }
}
