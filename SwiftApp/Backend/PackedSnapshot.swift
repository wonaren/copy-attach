import Foundation

enum PackedSnapshot {
    struct Contents {
        var items: [ClipboardItem] = []
        var favoriteIds: Set<Int> = []
        var slotByEntryId: [Int: Int] = [:]
        var tagsByEntryId: [Int: [String]] = [:]
    }

    fileprivate static let magic: [UInt8] = Array("CSNP".utf8)
    fileprivate static let version: UInt32 = 4
    fileprivate static let headerLength = 16
    fileprivate static let rowHeaderLength = 64
    fileprivate static let rowFlagFavorite: UInt32 = 1
    fileprivate static let rowQuickSlotShift: UInt32 = 1
    fileprivate static let rowQuickSlotMask: UInt32 = 0x0F

    static func decodeItems(from ptr: UnsafeRawPointer, length: Int) -> Contents? {
        guard length >= headerLength else { return nil }
        for (index, byte) in magic.enumerated() {
            guard ptr.load(fromByteOffset: index, as: UInt8.self) == byte else { return nil }
        }
        guard readUInt32(ptr, at: 4) == version else { return nil }
        let count = Int(readUInt32(ptr, at: 8))
        guard count >= 0, length >= headerLength + count &* rowHeaderLength else { return nil }

        var items: [ClipboardItem] = []
        items.reserveCapacity(count)
        var favoriteIds: Set<Int> = []
        var slotByEntryId: [Int: Int] = [:]
        var tagsByEntryId: [Int: [String]] = [:]
        var offset = headerLength

        let profiling = Perf.isEnabled
        var stringNs: UInt64 = 0

        for _ in 0..<count {
            guard offset <= length - rowHeaderLength else { return nil }
            let entryType = readInt32(ptr, at: offset)
            let id = Int(readInt64(ptr, at: offset + 4))
            let timestampRaw = readInt64(ptr, at: offset + 12)
            let timestamp = UInt64(bitPattern: timestampRaw)
            let dbId = Int(readInt64(ptr, at: offset + 20))
            let width = Int(readInt32(ptr, at: offset + 28))
            let height = Int(readInt32(ptr, at: offset + 32))
            let customLabelLength = Int(readUInt32(ptr, at: offset + 36))
            let labelLength = Int(readUInt32(ptr, at: offset + 40))
            let sourceNameLength = Int(readUInt32(ptr, at: offset + 44))
            let sourceBundleIdLength = Int(readUInt32(ptr, at: offset + 48))
            let previewLength = Int(readUInt32(ptr, at: offset + 52))
            let flags = readUInt32(ptr, at: offset + 56)
            let tagsLength = Int(readUInt32(ptr, at: offset + 60))
            if flags & rowFlagFavorite != 0 {
                favoriteIds.insert(id)
            }
            let quickSlot = Int((flags >> rowQuickSlotShift) & rowQuickSlotMask)
            if quickSlot >= 1, quickSlot <= 9 {
                slotByEntryId[id] = quickSlot
            }

            let stringBytes = customLabelLength + labelLength + sourceNameLength + sourceBundleIdLength + previewLength + tagsLength
            guard stringBytes >= 0, offset <= length - rowHeaderLength - stringBytes else { return nil }

            var span = offset + rowHeaderLength
            let strT0 = profiling ? Perf.nowNs() : 0
            let customLabel = readString(ptr, at: span, byteCount: customLabelLength)
            span += customLabelLength
            let label = readString(ptr, at: span, byteCount: labelLength)
            span += labelLength
            let sourceName = readString(ptr, at: span, byteCount: sourceNameLength)
            span += sourceNameLength
            let sourceBundleId = readString(ptr, at: span, byteCount: sourceBundleIdLength)
            span += sourceBundleIdLength
            let preview = readString(ptr, at: span, byteCount: previewLength)
            span += previewLength
            if tagsLength > 0 {
                tagsByEntryId[id] = readString(ptr, at: span, byteCount: tagsLength).components(separatedBy: "\n")
                span += tagsLength
            }
            if profiling { stringNs &+= Perf.nowNs() &- strT0 }

            switch entryType {
            case 0:
                items.append(.text(
                    entryId: id,
                    timestamp: timestamp,
                    customLabel: customLabel,
                    label: label,
                    sourceName: sourceName,
                    sourceBundleId: sourceBundleId,
                    preview: preview
                ))
            case 1:
                items.append(.image(
                    entryId: id,
                    dbId: dbId,
                    width: width,
                    height: height,
                    timestamp: timestamp,
                    customLabel: customLabel,
                    label: label,
                    sourceName: sourceName,
                    sourceBundleId: sourceBundleId
                ))
            default:
                return nil
            }
            offset = span
        }
        if profiling, count > 0 {
            Perf.emitSpan("swift", "snapshot.decode.strings", durNs: stringNs, val: Int64(count))
        }
        return Contents(items: items, favoriteIds: favoriteIds,
                        slotByEntryId: slotByEntryId, tagsByEntryId: tagsByEntryId)
    }

    fileprivate static func readUInt32(_ ptr: UnsafeRawPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    fileprivate static func readInt32(_ ptr: UnsafeRawPointer, at offset: Int) -> Int32 {
        Int32(littleEndian: ptr.loadUnaligned(fromByteOffset: offset, as: Int32.self))
    }

    fileprivate static func readInt64(_ ptr: UnsafeRawPointer, at offset: Int) -> Int64 {
        Int64(littleEndian: ptr.loadUnaligned(fromByteOffset: offset, as: Int64.self))
    }

    fileprivate static func readString(_ ptr: UnsafeRawPointer, at offset: Int, byteCount: Int) -> String {
        guard byteCount > 0 else { return "" }
        let base = ptr.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
        return String(decoding: UnsafeBufferPointer(start: base, count: byteCount), as: UTF8.self)
    }
}
