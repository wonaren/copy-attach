import AppKit
import SwiftUI

extension HistoryPopupContent {
    func handleEscape() {
        if editingItemId != nil {
            cancelInlineEditing()
        } else if queueManager.hasItems {
            withAnimation(AppleMotion.snappy) {
                queueManager.cancel()
            }
        } else if showPreview {
            closePreview()
        } else {
            searchText = ""
            if let popup = popupWindow {
                popup.closeWithAnimation()
            } else {
                onClose()
            }
        }
    }

    func togglePreview() {
        if showPreview { closePreview(); return }
        let itemIndex = selectedIndex - 1
        guard itemIndex >= 0, itemIndex < displayItems.count else { return }
        let target = displayItems[itemIndex]
        if popupWindow?.hoverPreviewPanel != nil, hoverPreviewEntryId == target.id {
            expandHoverPreview()
            return
        }
        openPreview(item: target)
    }

    func pinSelectedImage() -> Bool {
        let itemIndex = selectedIndex - 1
        guard itemIndex >= 0, itemIndex < displayItems.count else { return false }
        return pinImage(displayItems[itemIndex])
    }

    @discardableResult
    func pinImage(_ item: ClipboardItem) -> Bool {
        guard case .image(_, let dbId, let width, let height, _, _, _, _, _) = item else { return false }
        if PinWindow.focus(entryId: item.id) {
            closePreview()
            if let popup = popupWindow { popup.closeWithAnimation() } else { onClose() }
            return true
        }
        guard dbId != 0 else {
            showToast("图片仍在编码，请稍后再试", icon: "photo")
            return true
        }

        if showPreview, let preview = popupWindow?.previewPanel, preview.itemId == item.id {
            let handoff = preview.largePinHandoff()
            if let decoded = handoff.decoded {
                PinWindow.pin(image: decoded, item: item, from: handoff.imageRect, targetCenter: nil)
                if let popup = popupWindow { popup.closeWithAnimation() } else { onClose() }
                return true
            }
            pinImageAsync(item: item, dbId: dbId, width: width, height: height, source: preview)
            return true
        }

        if let mini = popupWindow?.hoverPreviewPanel, mini.itemId == item.id {
            pinImageAsync(item: item, dbId: dbId, width: width, height: height, source: mini)
            return true
        }

        closePreview()
        pinImageAsync(item: item, dbId: dbId, width: width, height: height)
        return true
    }

    private func pinImageAsync(item: ClipboardItem, dbId: Int, width: Int, height: Int,
                               source: PreviewWindow? = nil) {
        let screen = source?.screen ?? popupWindow?.screen ?? NSScreen.main
        let budget = ImageDecode.previewBudget(width: width, height: height,
                                               screenSize: screen?.frame.size ?? CGSize(width: 1440, height: 900),
                                               scale: screen?.backingScaleFactor ?? 2)
        let center = popupWindow.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? NSEvent.mouseLocation
        let startFrame = source.map { $0.presentation == .large ? $0.largeImageScreenRect() : $0.frame }
        let targetCenter = source?.presentation == .mini ? center : nil
        let session = popupWindow?.closeSessionGeneration
        let token = ImageDecode.beginPreviewSession()
        Task { @MainActor in
            defer { ImageDecode.endPreviewSession(token) }
            guard let decoded = await ImageDecode.previewImageAsync(dbId: dbId, sourceWidth: width,
                                                                    sourceHeight: height, maxPixel: budget) else {
                showToast("图片加载失败，请重试", icon: "exclamationmark.triangle.fill")
                return
            }
            if let startFrame {
                PinWindow.pin(image: decoded, item: item, from: startFrame, targetCenter: targetCenter)
            } else {
                PinWindow.pin(image: decoded, item: item, center: center)
            }
            guard let popup = popupWindow else { return onClose() }
            guard popup.closeSessionGeneration == session else { return }
            popup.closeWithAnimation()
        }
    }

    func pinPreviewedImage() -> Bool {
        guard showPreview, let preview = popupWindow?.previewPanel else { return false }
        return pinImage(preview.item)
    }

    func openPreview(item: ClipboardItem) {
        guard let popup = popupWindow, popup.isOpenOrOpening, !isDismissing else { return }
        previewOpenTask?.cancel()
        previewOpenTask = nil
        if case .image(_, 0, _, _, _, _, _, _, _) = item {
            showToast("图片仍在编码，请稍后再试", icon: "photo")
            return
        }
        closeHoverPreview()
        guard let previewItem = fullTextItem(item) else {
            showToast("内容加载失败，请重试", icon: "exclamationmark.triangle.fill")
            return
        }
        if case .image(_, let dbId, let width, let height, _, _, _, _, _) = previewItem {
            let screen = popup.screen ?? NSScreen.main
            let budget = ImageDecode.previewBudget(
                width: width,
                height: height,
                screenSize: screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900),
                scale: screen?.backingScaleFactor ?? 2
            )
            if let cached = ImageDecode.cachedPreviewImage(dbId: dbId, maxPixel: budget) {
                presentPreviewWindow(item: previewItem, initialPreview: cached, in: popup)
                return
            }
            let session = popup.closeSessionGeneration
            previewOpenTask = Task { @MainActor in
                let predecoded = await ImageDecode.predecodeImage(
                    dbId: dbId,
                    sourceWidth: width,
                    sourceHeight: height,
                    maxPixel: budget
                )
                guard !Task.isCancelled,
                      let currentPopup = popupWindow,
                      currentPopup === popup,
                      currentPopup.isOpenOrOpening,
                      currentPopup.closeSessionGeneration == session,
                      !isDismissing,
                      !showPreview else { return }
                previewOpenTask = nil
                presentPreviewWindow(item: previewItem, initialPreview: predecoded, in: currentPopup)
            }
            return
        }
        presentPreviewWindow(item: previewItem, initialPreview: nil, in: popup)
    }

    private func presentPreviewWindow(item previewItem: ClipboardItem,
                                      initialPreview: DecodedImage?,
                                      in popup: HistoryPopupWindow) {
        let perfPreview = PerfSpan.start("swift", "preview.open")
        let popupCenter = NSPoint(x: popup.frame.midX, y: popup.frame.midY)
        let preview = PreviewWindow(
            item: previewItem,
            centerAt: popupCenter,
            initialPreview: initialPreview,
            onPaste: { self.pasteItem(id: $0) },
            onClose: { self.closePreview() },
            onPin: { _ = self.pinPreviewedImage() },
            onDismiss: { self.closePreview() }
        )
        popup.previewPanel = preview
        preview.alphaValue = 0
        NSApp.activate(ignoringOtherApps: true)
        preview.orderFrontRegardless()
        preview.fadeIn()
        showPreview = true
        onboarding.record(.previewed)
        onboarding.refreshSpotlight()
        perfPreview?.end()
    }

    func closePreview() {
        previewOpenTask?.cancel()
        previewOpenTask = nil
        var changed = false
        if showPreview {
            showPreview = false
            popupWindow?.previewPanel?.fadeOutAndClose()
            popupWindow?.previewPanel = nil
            changed = true
        }
        let hadHover = popupWindow?.hoverPreviewPanel != nil
        closeHoverPreview()
        if hadHover {
            changed = true
        }
        if changed {
            onboarding.refreshSpotlight()
        }
    }

    func updatePreviewContent(item: ClipboardItem) {
        guard showPreview, let preview = popupWindow?.previewPanel else { return }
        previewOpenTask?.cancel()
        previewOpenTask = nil
        if case .image(_, 0, _, _, _, _, _, _, _) = item {
            closePreview()
            return
        }
        guard let previewItem = fullTextItem(item) else {
            closePreview()
            return
        }
        if case .image(_, let dbId, let width, let height, _, _, _, _, _) = previewItem {
            let screen = preview.screen ?? popupWindow?.screen ?? NSScreen.main
            let budget = ImageDecode.previewBudget(
                width: width,
                height: height,
                screenSize: screen?.visibleFrame.size ?? CGSize(width: 1440, height: 900),
                scale: screen?.backingScaleFactor ?? 2
            )
            if let cached = ImageDecode.cachedPreviewImage(dbId: dbId, maxPixel: budget) {
                preview.updateContent(item: previewItem, initialPreview: cached)
                return
            }
            previewOpenTask = Task { @MainActor in
                let predecoded = await ImageDecode.predecodeImage(
                    dbId: dbId,
                    sourceWidth: width,
                    sourceHeight: height,
                    maxPixel: budget
                )
                guard !Task.isCancelled,
                      showPreview,
                      let current = popupWindow?.previewPanel,
                      current === preview else { return }
                previewOpenTask = nil
                current.updateContent(item: previewItem, initialPreview: predecoded)
            }
            return
        }
        preview.updateContent(item: previewItem)
    }

    func fullTextItem(_ item: ClipboardItem) -> ClipboardItem? {
        switch item {
        case .text(let entryId, let timestamp, let customLabel, let label, let sourceName, let sourceBundleId, _):
            let perfText = PerfSpan.start("swift", "preview.load_full_text")
            if let span = perfText { span.val = Int64(entryId) }
            defer { perfText?.end() }
            guard let full = item.fullText else {
                debugLog("fullTextItem: failed to load full text for entry \(entryId)")
                return nil
            }
            return .text(entryId: entryId, timestamp: timestamp,
                         customLabel: customLabel,
                         label: label, sourceName: sourceName, sourceBundleId: sourceBundleId,
                         preview: full)
        default:
            return item
        }
    }
}
