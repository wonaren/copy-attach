import AppKit
import SwiftUI

extension HistoryPopupContent {
    func handleEscape() {
        if editingItemId != nil {
            cancelInlineEditing()
        } else if PasteQueueManager.shared.hasItems {
            withAnimation(AppleMotion.snappy) {
                PasteQueueManager.shared.cancel()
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
            showPreview = false
            popupWindow?.previewPanel = nil
            OnboardingGuide.shared.refreshSpotlight()
            let handoff = preview.largePinHandoff()
            if let decoded = handoff.decoded {
                PinWindow.pin(image: decoded, item: item, from: handoff.imageRect, targetCenter: nil)
                DispatchQueue.main.async {
                    preview.orderOut(nil)
                    preview.close()
                }
                if let popup = popupWindow { popup.closeWithAnimation() } else { onClose() }
                return true
            }
            pinImageAsync(item: item, dbId: dbId, width: width, height: height,
                          handoffWindow: preview, keepWindowSize: true)
            return true
        }

        if let mini = popupWindow?.hoverPreviewPanel, mini.itemId == item.id {
            detachHoverPreviewForHandoff()
            pinImageAsync(item: item, dbId: dbId, width: width, height: height,
                          handoffWindow: mini, keepWindowSize: false)
            return true
        }

        closePreview()
        pinImageAsync(item: item, dbId: dbId, width: width, height: height,
                      handoffWindow: nil, keepWindowSize: false)
        return true
    }

    private func detachHoverPreviewForHandoff() {
        cancelPendingHoverPreview()
        hoverPreviewHideTask?.cancel()
        hoverPreviewHideTask = nil
        sidePreviewAutoHideTask?.cancel()
        sidePreviewAutoHideTask = nil
        hoverPreviewEntryId = nil
        hoverPreviewItem = nil
        hoverPreviewSource = nil
        keyboardPreviewTargetId = nil
        popupWindow?.hoverPreviewPanel = nil
        OnboardingGuide.shared.refreshSpotlight()
    }

    private func pinImageAsync(item: ClipboardItem, dbId: Int, width: Int, height: Int,
                               handoffWindow: PreviewWindow?, keepWindowSize: Bool) {
        let screen = handoffWindow?.screen ?? popupWindow?.screen ?? NSScreen.main
        let budget = ImageDecode.previewBudget(width: width, height: height,
                                               screenSize: screen?.frame.size ?? CGSize(width: 1440, height: 900),
                                               scale: screen?.backingScaleFactor ?? 2)
        let center = popupWindow.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) } ?? NSEvent.mouseLocation
        let session = popupWindow?.closeSessionGeneration
        if pinPreviewSessionToken == nil {
            pinPreviewSessionToken = ImageDecode.beginPreviewSession()
        }
        let token = pinPreviewSessionToken
        Task { @MainActor in
            defer {
                if let handoffWindow {
                    DispatchQueue.main.async {
                        handoffWindow.orderOut(nil)
                        handoffWindow.close()
                    }
                }
                if let token {
                    ImageDecode.endPreviewSession(token)
                }
                if pinPreviewSessionToken == token {
                    pinPreviewSessionToken = nil
                }
            }
            guard let decoded = await ImageDecode.previewImageAsync(dbId: dbId, sourceWidth: width,
                                                                    sourceHeight: height, maxPixel: budget) else {
                showToast("图片加载失败，请重试", icon: "exclamationmark.triangle.fill")
                return
            }
            if let handoffWindow {
                let startFrame = keepWindowSize ? handoffWindow.largeImageScreenRect() : handoffWindow.frame
                PinWindow.pin(image: decoded, item: item, from: startFrame,
                              targetCenter: keepWindowSize ? nil : center)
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
        let perfPreview = PerfSpan.start("swift", "preview.open")
        guard let popup = popupWindow, popup.isOpenOrOpening, !isDismissing else { return }
        if case .image(_, 0, _, _, _, _, _, _, _) = item {
            perfPreview?.end()
            showToast("图片仍在编码，请稍后再试", icon: "photo")
            return
        }
        closeHoverPreview()
        let popupCenter = NSPoint(x: popup.frame.midX, y: popup.frame.midY)
        guard let previewItem = fullTextItem(item) else {
            showToast("内容加载失败，请重试", icon: "exclamationmark.triangle.fill")
            return
        }
        let preview = PreviewWindow(
            item: previewItem,
            centerAt: popupCenter,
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
        OnboardingGuide.shared.record(.previewed)
        OnboardingGuide.shared.refreshSpotlight()
        perfPreview?.end()
    }

    func closePreview() {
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
            OnboardingGuide.shared.refreshSpotlight()
        }
    }

    func updatePreviewContent(item: ClipboardItem) {
        guard showPreview, let preview = popupWindow?.previewPanel else { return }
        if case .image(_, 0, _, _, _, _, _, _, _) = item {
            closePreview()
            return
        }
        guard let previewItem = fullTextItem(item) else {
            closePreview()
            return
        }
        preview.updateContent(item: previewItem)
    }

    func fullTextItem(_ item: ClipboardItem) -> ClipboardItem? {
        switch item {
        case .text(let entryId, let timestamp, let customLabel, let label, let sourceName, let sourceBundleId, _, let displayPreview):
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
                         preview: full, displayPreview: displayPreview)
        default:
            return item
        }
    }
}
