import AppKit
import SwiftUI

extension HistoryPopupContent {
    var favoriteTags: [String] {
        let favorites = backend.favoriteIds
        return Set(backend.tagsByEntryId.lazy.filter { favorites.contains($0.key) }.flatMap(\.value)).sorted()
    }

    var allTags: [String] {
        Set(backend.tagsByEntryId.values.joined()).sorted()
    }

    var activeTag: String? {
        guard filterMode == .favorites, let selectedTag, favoriteTags.contains(selectedTag) else { return nil }
        return selectedTag
    }

    @ViewBuilder
    var tagFilterStrip: some View {
        let tags = filterMode == .favorites ? favoriteTags : []
        if !tags.isEmpty {
            let active = activeTag
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    TagChip(title: "全部", isSelected: active == nil) { selectTag(nil) }
                    ForEach(tags, id: \.self) { tag in
                        TagChip(title: tag, isSelected: active == tag) { selectTag(tag) }
                    }
                }
            }
            .onHover { setSwipeSuppressed($0) }
            .onDisappear { setSwipeSuppressed(false) }
        }
    }

    private func setSwipeSuppressed(_ suppressed: Bool) {
        (popupWindow?.focusTargetView as? PopupHostingView)?.swipeSuppressed = suppressed
    }

    private func selectTag(_ tag: String?) {
        guard tag != selectedTag else { return }
        commitPendingInlineEdit()
        closePreview()
        selectedTag = tag
        mouseSelectedItemId = nil
        if selectedIndex != 0 {
            selectedIndex = displayItems.isEmpty ? 0 : 1
        }
        scrollTarget = listTopAnchorID
    }

    var newFavoriteTextButton: some View {
        Button { createFavoriteText() } label: {
            Label("新建文本", systemImage: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(theme.popupPrimaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(theme.popupTagBackground))
                .contentShape(Capsule())
        }
        .buttonStyle(AppleTactileButtonStyle(scale: 0.94))
        .focusable(false)
    }

    func createFavoriteText() {
        let draft = FavoriteTextDraft(tags: activeTag.map { [$0] } ?? [])
        presentTextEditor(title: "新建收藏文本", draft: draft) { draft in
            switch backend.createFavoriteText(draft) {
            case .success(let created):
                finishTextSave(entryId: created.entryId,
                               message: created.reused ? "内容已存在，已加入收藏" : "已新建收藏文本")
                return nil
            case .failure(let error):
                return error.message
            }
        }
    }

    func editText(of item: ClipboardItem) {
        guard let full = item.fullText else {
            showToast("内容加载失败，请重试", icon: "exclamationmark.triangle.fill")
            return
        }
        let draft = FavoriteTextDraft(text: full, remark: item.customLabel, tags: backend.tagsByEntryId[item.id] ?? [])
        presentTextEditor(title: "编辑内容", draft: draft) { draft in
            if let error = backend.updateText(entryId: item.id, draft: draft) { return error.message }
            finishTextSave(entryId: item.id, message: "已保存")
            return nil
        }
    }

    private func presentTextEditor(title: String,
                                   draft: FavoriteTextDraft,
                                   save: @escaping (FavoriteTextDraft) -> String?) {
        guard let popup = popupWindow, popup.isOpenOrOpening else {
            debugLog("presentTextEditor: popup is not open; editor skipped")
            return
        }
        guard !isTextEditorPending, !popup.isPresentingModalPanel else {
            debugLog("presentTextEditor: editor already pending or presenting")
            showToast("请先完成当前编辑", icon: "exclamationmark.triangle.fill")
            return
        }
        commitPendingInlineEdit(restoreFocus: false)
        closePreview()
        isTextEditorPending = true
        let tags = allTags
        DispatchQueue.main.async {
            defer { isTextEditorPending = false }
            withModalPopup { popup in
                FavoriteTextPanel.run(title: title, draft: draft, knownTags: tags, over: popup, save: save)
            }
        }
    }

    @discardableResult
    private func withModalPopup(_ body: (HistoryPopupWindow) -> Void) -> Bool {
        guard let popup = popupWindow, popup.isOpenOrOpening else {
            debugLog("withModalPopup: popup is not open; skipping the modal panel")
            return false
        }
        guard !popup.isPresentingModalPanel else {
            debugLog("withModalPopup: another modal panel is already open")
            showToast("请先完成当前编辑", icon: "exclamationmark.triangle.fill")
            return false
        }
        popup.isPresentingModalPanel = true
        defer { popup.isPresentingModalPanel = false }
        body(popup)
        guard popup.isVisible else { return true }
        popup.makeKey()
        restoreContainerFocus()
        return true
    }

    private func finishTextSave(entryId: Int, message: String) {
        refreshSearchResults()
        if let activeTag, backend.tagsByEntryId[entryId]?.contains(activeTag) != true {
            selectedTag = nil
        }
        showToast(message)
        DispatchQueue.main.async {
            restoreSelection(entryId)
            if let index = displayItems.firstIndex(where: { $0.id == entryId }) {
                scrollTarget = scrollTargetForItem(at: index)
            }
        }
    }

    func applyTags(_ tags: [String], to item: ClipboardItem) {
        let anchorId = selectedItemId
        if let error = backend.setTags(entryId: item.id, tags: tags) {
            showToast(error.message, icon: "exclamationmark.triangle.fill")
            return
        }
        refreshSearchResults()
        showToast(tags.isEmpty ? "已清除标签" : "标签已更新", icon: "tag.fill")
        DispatchQueue.main.async { restoreSelection(anchorId) }
    }

    func tagMenu(for item: ClipboardItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let current = backend.tagsByEntryId[item.id] ?? []
        for tag in allTags {
            let isOn = current.contains(tag)
            let entry = menuItem(title: tag) {
                applyTags(isOn ? current.filter { $0 != tag } : current + [tag], to: item)
            }
            entry.state = isOn ? .on : .off
            menu.addItem(entry)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(menuItem(title: "新建标签…") { promptForTag(item: item) })
        if !current.isEmpty {
            menu.addItem(menuItem(title: "移除全部标签") { applyTags([], to: item) })
        }
        return menu
    }

    private func menuItem(title: String, action: @escaping () -> Void) -> NSMenuItem {
        let handler = ContextMenuItemTarget(action)
        let item = NSMenuItem(title: title, action: #selector(ContextMenuItemTarget.invoke(_:)), keyEquivalent: "")
        item.target = handler
        item.representedObject = handler
        return item
    }

    private func promptForTag(item: ClipboardItem) {
        let alert = NSAlert()
        alert.messageText = "新建标签"
        alert.informativeText = "最多 24 个字，多个标签用逗号分隔。"
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        var added: [String] = []
        let presented = withModalPopup { _ in
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            added = FavoriteTextDraft.parseTags(field.stringValue)
        }
        guard presented, !added.isEmpty else { return }
        let current = backend.tagsByEntryId[item.id] ?? []
        applyTags(current + added.filter { !current.contains($0) }, to: item)
    }
}
