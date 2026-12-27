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
                    TagChip(title: "全部", isSelected: active == nil, isTag: false) { selectTag(nil) }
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
        pinnedPasteAnchor = nil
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
        presentTextEditor(
            isEditing: false,
            title: "新建收藏文本",
            subtitle: "保存后直接进入「收藏」，支持搜索、标签筛选与右 ⌘1~9 快捷槽位。",
            iconName: "doc.badge.plus",
            draft: draft
        ) { draft in
            let previousFavorites = backend.favoriteIds
            switch backend.createFavoriteText(draft) {
            case .success(let created):
                let hasMetadata = !draft.remark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !draft.tags.isEmpty
                let message: String
                if !created.reused {
                    message = "已新建收藏文本"
                } else if previousFavorites.contains(created.entryId) {
                    message = hasMetadata ? "内容已存在，已更新" : "内容已存在，已在收藏中"
                } else {
                    message = "内容已存在，已加入收藏"
                }
                finishTextSave(entryId: created.entryId, message: message)
                return nil
            case .failure(let error):
                return error.message
            }
        }
    }

    func editText(of item: ClipboardItem) {
        commitPendingInlineEdit(restoreFocus: false)
        let fresh = backend.items.first(where: { $0.id == item.id }) ?? item
        guard let full = fresh.fullText else {
            showToast("内容加载失败，请重试", icon: "exclamationmark.triangle.fill")
            return
        }
        let draft = FavoriteTextDraft(text: full, remark: fresh.customLabel, tags: backend.tagsByEntryId[fresh.id] ?? [])
        presentTextEditor(
            isEditing: true,
            title: "编辑内容",
            subtitle: "修改后保留原有收藏状态、快捷槽位与标签，并同步更新搜索索引。",
            iconName: "square.and.pencil",
            draft: draft
        ) { draft in
            if let error = backend.updateText(entryId: fresh.id, draft: draft) { return error.message }
            finishTextSave(entryId: fresh.id, message: "已保存")
            return nil
        }
    }

    private func presentTextEditor(
        isEditing: Bool,
        title: String,
        subtitle: String,
        iconName: String,
        draft: FavoriteTextDraft,
        save: @escaping (FavoriteTextDraft) -> String?
    ) {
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
            isTextEditorPending = false
            guard let popup = popupWindow, popup.isOpenOrOpening, !popup.isPresentingModalPanel else {
                debugLog("presentTextEditor: popup closed or modal opened before presentation; skipping")
                return
            }
            let model = FavoriteTextModel(
                isEditing: isEditing,
                title: title,
                subtitle: subtitle,
                iconName: iconName,
                draft: draft,
                knownTags: tags,
                save: save
            )
            _ = PopupSheetSession.present(
                size: NSSize(width: 460, height: 410),
                over: popup,
                canDismissOnOutsideClick: { !model.hasUnsavedChanges },
                onSubmitShortcut: { model.submit() },
                content: { dismiss in
                    model.attachDismiss(dismiss)
                    return FavoriteTextEditor(model: model)
                },
                onFinished: {
                    guard popup.isVisible else { return }
                    popup.makeKey()
                    restoreContainerFocus()
                }
            )
        }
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
        let wasFavorite = backend.favoriteIds.contains(item.id)
        if let error = backend.setTags(entryId: item.id, tags: tags) {
            showToast(error.message, icon: "exclamationmark.triangle.fill")
            return
        }
        let autoFavorited = !wasFavorite && backend.favoriteIds.contains(item.id)
        refreshSearchResults()
        let message = tags.isEmpty
            ? "已清除标签"
            : (autoFavorited ? "已添加标签并加入收藏" : "标签已更新")
        showToast(message, icon: "tag.fill")
        DispatchQueue.main.async { restoreSelection(anchorId) }
    }

    func tagMenu(for item: ClipboardItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let current = backend.tagsByEntryId[item.id] ?? []
        for tag in allTags {
            let isOn = current.contains(tag)
            let entry = menuItem(title: TagColor.displayTitle(tag)) {
                applyTags(isOn ? current.filter { $0 != tag } : current + [tag], to: item)
            }
            entry.image = TagColor.menuIcon(for: tag)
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
        guard let popup = popupWindow, popup.isOpenOrOpening else {
            debugLog("promptForTag: popup is not open; skipping")
            return
        }
        guard !isTextEditorPending, !popup.isPresentingModalPanel else {
            debugLog("promptForTag: editor already pending or presenting")
            showToast("请先完成当前编辑", icon: "exclamationmark.triangle.fill")
            return
        }
        commitPendingInlineEdit(restoreFocus: false)
        closePreview()
        isTextEditorPending = true
        let current = backend.tagsByEntryId[item.id] ?? []
        let suggested = allTags.filter { !current.contains($0) }
        DispatchQueue.main.async {
            isTextEditorPending = false
            guard let popup = popupWindow, popup.isOpenOrOpening, !popup.isPresentingModalPanel else {
                debugLog("promptForTag: popup closed or modal opened before presentation; skipping")
                return
            }
            let model = QuickTagModel(existingTags: current, suggestedTags: suggested) { added in
                let merged = current + added.filter { !current.contains($0) }
                let anchorId = selectedItemId
                let wasFavorite = backend.favoriteIds.contains(item.id)
                if let error = backend.setTags(entryId: item.id, tags: merged) {
                    return error.message
                }
                let autoFavorited = !wasFavorite && backend.favoriteIds.contains(item.id)
                refreshSearchResults()
                showToast(autoFavorited ? "已添加标签并加入收藏" : "标签已更新", icon: "tag.fill")
                DispatchQueue.main.async { restoreSelection(anchorId) }
                return nil
            }
            let sheetHeight: CGFloat = suggested.isEmpty ? 200 : 244
            _ = PopupSheetSession.present(
                size: NSSize(width: 400, height: sheetHeight),
                over: popup,
                canDismissOnOutsideClick: { !model.hasUnsavedChanges },
                onSubmitShortcut: { model.submit() },
                submitOnPlainReturn: true,
                content: { dismiss in
                    model.attachDismiss(dismiss)
                    return QuickTagSheet(model: model)
                },
                onFinished: {
                    guard popup.isVisible else { return }
                    popup.makeKey()
                    restoreContainerFocus()
                }
            )
        }
    }
}
