import AppKit
import SwiftUI

enum FilterMode: String, CaseIterable {
    case favorites
    case remarks
    case all
    case image
    case text
    case slots

    var icon: String {
        switch self {
        case .favorites: return "star.fill"
        case .slots: return "command.square"
        case .all: return "line.3.horizontal"
        case .image: return "photo"
        case .text: return "doc.text"
        case .remarks: return "tag.fill"
        }
    }

    var title: String {
        switch self {
        case .favorites: return "收藏"
        case .slots: return "槽位"
        case .all: return "全部"
        case .image: return "图片"
        case .text: return "文本"
        case .remarks: return "备注"
        }
    }
}

private struct PopupRow: Identifiable {
    let index: Int
    let item: ClipboardItem

    var id: Int { item.id }
}

private struct PopupSection: Identifiable {
    let id: Int
    let timestamp: UInt64
    let isFirst: Bool
    let showsHeader: Bool
    let rows: [PopupRow]
}

private struct RowFramePreferenceKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct QuickSlotDialAnchorPreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .null
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isNull { value = next }
    }
}

struct SelectedRowAnchor: Equatable {
    let entryId: Int
    let rect: CGRect
}

final class SelectedRowAnchorBox {
    var value: SelectedRowAnchor?
}

private struct SelectedRowAnchorPreferenceKey: PreferenceKey {
    static let defaultValue: SelectedRowAnchor? = nil
    static func reduce(value: inout SelectedRowAnchor?, nextValue: () -> SelectedRowAnchor?) {
        if let next = nextValue() { value = next }
    }
}

final class ContextMenuItemTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc(invoke:) func invoke(_ sender: Any?) { action() }
}

struct HistoryPopupContent: View {
    static let singleClickUsesItemKey = "SingleClickUsesHistoryItem"
    static let textSidePreviewEnabledKey = "TextSidePreviewEnabled"
    static let imageSidePreviewEnabledKey = "ImageSidePreviewEnabled"
    static let popupBackgroundOpacityKey = "PopupBackgroundOpacity"
    static let popupBackgroundOpacityDefault = 0.7
    static let popupBackgroundOpacityRange = 0.30...1.0
    static let menuBarIconKey = "ShowMenuBarIcon"
    static let menuBarHintDismissedKey = "MenuBarHintDismissed"

    let onClose: () -> Void

    @ObservedObject var backend = ClipboardBackend.shared
    @ObservedObject var queueManager = PasteQueueManager.shared
    @ObservedObject var onboarding = OnboardingGuide.shared
    @State var selectedIndex: Int = ClipboardBackend.shared.items.isEmpty ? 0 : 1
    @AppStorage(HistoryPopupContent.singleClickUsesItemKey) private var singleClickUsesItem = false
    @AppStorage(HistoryPopupContent.textSidePreviewEnabledKey) var textSidePreviewEnabled = false
    @AppStorage(HistoryPopupContent.imageSidePreviewEnabledKey) var imageSidePreviewEnabled = true
    @AppStorage(HistoryPopupContent.popupBackgroundOpacityKey) private var popupBackgroundOpacity = HistoryPopupContent.popupBackgroundOpacityDefault
    @AppStorage(HistoryPopupContent.menuBarIconKey) private var showMenuBarIcon = true
    @AppStorage(HistoryPopupContent.menuBarHintDismissedKey) private var menuBarHintDismissed = false
    @State var mouseSelectedItemId: Int?
    @State var showPreview: Bool = false
    @State var previewOpenTask: Task<Void, Never>?
    @State var hoverPreviewEntryId: Int?
    @State var hoverPreviewItem: ClipboardItem?
    @State var hoverPreviewSource: HoverPreviewSource?
    @State var keyboardPreviewTargetId: Int?
    @State var selectedRowAnchorBox = SelectedRowAnchorBox()
    var selectedRowAnchor: SelectedRowAnchor? {
        get { selectedRowAnchorBox.value }
        nonmutating set { selectedRowAnchorBox.value = newValue }
    }
    @State var hoverPreviewPendingItem: ClipboardItem?
    @State var hoverPreviewPendingRect: NSRect?
    @State var hoverPreviewShowTask: Task<Void, Never>?
    @State var hoverPreviewHideTask: Task<Void, Never>?
    @State var sidePreviewAutoHideTask: Task<Void, Never>?
    @State var pinDragDecodeTask: Task<DecodedImage?, Never>?
    @State var pinDragMini: PreviewWindow?
    @State var pinDragItem: ClipboardItem?
    @State private var isControlPressed: Bool = false
    @State private var isCommandPressed: Bool = false
    @State private var isRightCommandPressed: Bool = false
    @State private var dialAnchor: CGRect = .null
    @State var pendingQuickSlotAnchor: Int?
    @Environment(\.appTheme) var theme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State var searchText: String = ""
    @State var effectiveSearchText: String = ""
    @State private var searchTask: Task<Void, Never>?
    @State var scrollTarget: Int?
    @State private var scrollUp = false
    let listTopAnchorID = 0

    @State var filterMode: FilterMode = FilterTabOrder.initialSelection
    @State var pendingFilterMode: FilterMode?
    @State var filterSwitchGeneration = 0
    @State var tabOrder: [FilterMode] = FilterTabOrder.saved
    @State var hiddenTabs: Set<FilterMode> = FilterTabOrder.savedHidden

    var visibleTabOrder: [FilterMode] { FilterTabOrder.visible(tabOrder, hidden: hiddenTabs) }

    @State private var contextMenuArmed = false
    @State private var pendingContextMenuRequest: PopupContextMenuRequest?

    @Namespace private var selectionNamespace

    @State var isDismissing: Bool = false
    @State private var isPopupPinned = false
    @State var pinnedPasteAnchor: Int?
    @State var selectedTag: String?
    @State var isTextEditorPending = false

    @State var toastMessage: String? = nil
    @State var toastIcon: String = "checkmark.circle.fill"
    @State private var toastDismissTask: Task<Void, Never>? = nil

    @ObservedObject var updater = UpdateDownloader.shared
    @ObservedObject var updateBadge = UpdateBadge.shared

    func showToast(_ message: String, icon: String = "checkmark.circle.fill") {
        toastDismissTask?.cancel()
        withAnimation(AppleMotion.snappy) {
            toastIcon = icon
            toastMessage = message
        }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if !Task.isCancelled {
                withAnimation(AppleMotion.snappy) {
                    toastMessage = nil
                }
            }
        }
    }

    @FocusState private var isSearchFocused: Bool
    @FocusState private var isContainerFocused: Bool

    @State var searchResults: [ClipboardItem] = []
    @State private var searchResultsGeneration = 0

    @State var editingItemId: Int? = nil
    @State var editingText: String = ""

    @State private var rowsReadyForAnimation = false

    private struct DisplayMemo {
        let itemsGeneration: Int
        let effectiveSearchText: String
        let searchResultsGeneration: Int
        let filterMode: FilterMode
        let activeTag: String?
        let startOfToday: Date
        let items: [ClipboardItem]
        let sections: [PopupSection]
        let textCount: Int
        let imageCount: Int
    }

    private final class DisplayMemoBox {
        var memo: DisplayMemo?
    }

    @State private var displayMemoBox = DisplayMemoBox()

    private var currentDisplayMemo: DisplayMemo {
        let today = Calendar.current.startOfDay(for: Date())
        let activeTag = activeTag
        if let memo = displayMemoBox.memo,
           memo.itemsGeneration == backend.itemsGeneration,
           memo.effectiveSearchText == effectiveSearchText,
           memo.searchResultsGeneration == searchResultsGeneration,
           memo.filterMode == filterMode,
           memo.activeTag == activeTag,
           memo.startOfToday == today {
            return memo
        }
        let base = effectiveSearchText.isEmpty ? backend.items : searchResults
        let filtered: [ClipboardItem]
        if filterMode == .all {
            filtered = base
        } else {
            filtered = base.filter { item in
                matches(item, filterMode: filterMode)
                    && (activeTag.map { backend.tagsByEntryId[item.id]?.contains($0) == true } ?? true)
            }
        }
        let sorted: [ClipboardItem]
        if filterMode == .slots {
            sorted = filtered.sorted {
                (backend.slotByEntryId[$0.id] ?? Int.max)
                    < (backend.slotByEntryId[$1.id] ?? Int.max)
            }
        } else {
            sorted = filtered
        }
        var sections: [PopupSection] = []
        var sectionTimestamp: UInt64?
        var sectionIsFirst = false
        var sectionRows: [PopupRow] = []
        var sectionDay: DateInterval?
        var hasSection = false
        var textCount = 0
        let calendar = Calendar.current
        for (index, item) in sorted.enumerated() {
            let date = Date(timeIntervalSince1970: TimeInterval(item.timestamp))
            let sameDay = sectionDay?.contains(date) ?? false
            let needsSeparator = filterMode != .slots && !sameDay
            if needsSeparator || sectionTimestamp == nil {
                if let timestamp = sectionTimestamp {
                    sections.append(PopupSection(id: DayGroup.separatorID(for: timestamp),
                                                 timestamp: timestamp,
                                                 isFirst: sectionIsFirst,
                                                 showsHeader: filterMode != .slots,
                                                 rows: sectionRows))
                }
                sectionTimestamp = item.timestamp
                sectionIsFirst = !hasSection
                hasSection = true
                sectionRows = []
                sectionDay = calendar.dateInterval(of: .day, for: date)
            }
            sectionRows.append(PopupRow(index: index, item: item))
            if item.isText { textCount += 1 }
        }
        if let timestamp = sectionTimestamp {
            sections.append(PopupSection(id: DayGroup.separatorID(for: timestamp),
                                         timestamp: timestamp,
                                         isFirst: sectionIsFirst,
                                         showsHeader: filterMode != .slots,
                                         rows: sectionRows))
        }
        let memo = DisplayMemo(itemsGeneration: backend.itemsGeneration,
                               effectiveSearchText: effectiveSearchText,
                               searchResultsGeneration: searchResultsGeneration,
                               filterMode: filterMode,
                               activeTag: activeTag,
                               startOfToday: today,
                               items: sorted,
                               sections: sections,
                               textCount: textCount,
                               imageCount: sorted.count - textCount)
        displayMemoBox.memo = memo
        return memo
    }

    var displayItems: [ClipboardItem] { currentDisplayMemo.items }

    private func refreshQuickSlotDial() {
        guard isRightCommandPressed, !isDismissing, !showPreview, editingItemId == nil,
              !dialAnchor.isNull,
              let popup = popupWindow, popup.isVisible,
              let hostingView = popup.focusTargetView else {
            QuickSlotDialWindow.shared.hide()
            return
        }
        let localCenter = NSPoint(x: dialAnchor.midX, y: dialAnchor.midY)
        let windowPoint = hostingView.convert(localCenter, to: nil)
        let screenPoint = popup.convertPoint(toScreen: windowPoint)
        QuickSlotDialWindow.shared.show(boundSlots: Set(backend.slotByEntryId.values),
                                        popupFrame: popup.frame,
                                        anchorY: screenPoint.y)
    }

    var maxIndex: Int { displayItems.count }

    private static var inlineEditAnimation: Animation? { ReduceMotion.animation(.easeOut(duration: 0.12)) }

    func startInlineEditing(for item: ClipboardItem) {
        if showPreview { closePreview() }
        closeHoverPreview()
        withAnimation(Self.inlineEditAnimation) {
            editingItemId = item.id
            editingText = item.customLabel
        }
    }

    func commitInlineEditing(entryId: Int, newText: String, restoreFocus: Bool = true) {
        guard editingItemId == entryId else { return }
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        var saved = false
        withAnimation(Self.inlineEditAnimation) {
            editingItemId = nil
            saved = backend.setCustomLabel(entryId: entryId, label: trimmed)
            if saved, !effectiveSearchText.isEmpty,
               let sIdx = searchResults.firstIndex(where: { $0.id == entryId }) {
                searchResults[sIdx] = searchResults[sIdx].withUpdatedCustomLabel(trimmed)
                searchResultsGeneration &+= 1
            }
        }
        if !saved {
            errorLog("commitInlineEditing: remark for entry \(entryId) was not saved")
            NSSound.beep()
        }
        if selectedIndex > maxIndex {
            selectedIndex = max(0, maxIndex)
        }
        if restoreFocus { restoreContainerFocus() }
    }

    func commitPendingInlineEdit(restoreFocus: Bool = true) {
        guard let entryId = editingItemId else { return }
        commitInlineEditing(entryId: entryId, newText: editingText, restoreFocus: restoreFocus)
    }

    func cancelInlineEditing() {
        withAnimation(Self.inlineEditAnimation) {
            editingItemId = nil
        }
        restoreContainerFocus()
    }

    func restoreContainerFocus() {
        let container = selectedIndex > 0
        isSearchFocused = !container
        isContainerFocused = container
        DispatchQueue.main.async {
            self.isSearchFocused = !container
            self.isContainerFocused = container
            if container, let window = self.popupWindow, let focusTarget = window.focusTargetView {
                window.makeFirstResponder(focusTarget)
            }
        }
    }

    private let popupWidth: CGFloat = 500
    let popupHeight: CGFloat

    var popupWindow: HistoryPopupWindow? {
        NSApp.windows.first(where: { $0 is HistoryPopupWindow }) as? HistoryPopupWindow
    }

    private var effectiveBackgroundOpacity: Double {
        if reduceTransparency || colorSchemeContrast == .increased { return 1.0 }
        return min(max(popupBackgroundOpacity, HistoryPopupContent.popupBackgroundOpacityRange.lowerBound),
                   HistoryPopupContent.popupBackgroundOpacityRange.upperBound)
    }

    private var popupContent: some View {
        ZStack {
            theme.popupBackground
                .opacity(effectiveBackgroundOpacity)

            if backend.items.isEmpty {
                emptyStateView
                    .transition(.appleScaleFade)
            } else {
                VStack(spacing: 4) {
                    searchField
                        .padding(.horizontal, 5)
                        .padding(.top, 6)

                    filterModeTabs
                        .padding(.horizontal, 5)

                    tagFilterStrip
                        .padding(.horizontal, 5)

                    filterPageContent
                        .animation(ReduceMotion.animation(.easeOut(duration: 0.18)), value: displayItems.isEmpty)
                }
                .padding(.all, 3)
                .transition(.appleScaleFade)
            }

            if let msg = toastMessage {
                VStack {
                    Spacer()
                    AppleToastCard(message: msg, iconName: toastIcon)
                        .padding(.bottom, 28)
                }
                .transition(.appleScaleFade)
                .zIndex(999)
            }
        }
        .opacity(isDismissing ? 0.0 : 1.0)
        .frame(width: popupWidth, height: popupHeight)
        .animation(ReduceMotion.animation(.easeOut(duration: 0.18)), value: backend.items.isEmpty)
        .onPreferenceChange(SpotlightFramePreferenceKey.self) { geometry in
            onboarding.updateSpotlightGeometry(geometry)
        }
    }

    private func handlePopupKey(_ key: PopupKey) -> Bool {
        if case .escape = key {
            if !isDismissing { handleEscape() }
            return true
        }
        guard !isDismissing, editingItemId == nil else { return false }
        switch key {
        case .up:
            Perf.instant("swift", "nav.input", data: "up")
            pinnedPasteAnchor = nil
            if selectedIndex > 0 {
                let nextIndex = selectedIndex - 1
                selectedIndex = nextIndex
                if nextIndex == 0 {
                    closeHoverPreview()
                } else {
                    scheduleKeyboardPreview(forItemAt: nextIndex - 1)
                }
            }
        case .down:
            Perf.instant("swift", "nav.input", data: "down")
            pinnedPasteAnchor = nil
            if selectedIndex < maxIndex {
                let nextIndex = selectedIndex + 1
                selectedIndex = nextIndex
                scheduleKeyboardPreview(forItemAt: nextIndex - 1)
            }
        case .enter(let shift):
            if queueManager.hasItems {
                startPasteQueue()
            } else if selectedIndex > 0 {
                selectItem(at: selectedIndex - 1, asPath: shift)
            } else {
                return false
            }
        case .space:
            guard !isRightCommandPressed else { return true }
            guard selectedIndex > 0 else { return false }
            togglePreview()
        case .left, .right:
            guard selectedIndex > 0 || (isSearchFocused && searchText.isEmpty) else { return false }
            switchFilterTab(direction: key == .left ? "left" : "right")
        case .escape:
            break
        }
        return true
    }

    @ViewBuilder
    private var keyboardContent: some View {
        if #available(macOS 14.0, *) {
            popupContent
                .focusable()
                .focusEffectDisabled()
                .focused($isContainerFocused)
                .onKeyPress(.upArrow) { handlePopupKey(.up) ? .handled : .ignored }
                .onKeyPress(.downArrow) { handlePopupKey(.down) ? .handled : .ignored }
                .onKeyPress(keys: [.return], phases: .down) { press in
                    handlePopupKey(.enter(shift: press.modifiers.contains(.shift))) ? .handled : .ignored
                }
                .onKeyPress(.escape) { handlePopupKey(.escape) ? .handled : .ignored }
                .onKeyPress(.space) { handlePopupKey(.space) ? .handled : .ignored }
                .onKeyPress(.leftArrow) { handlePopupKey(.left) ? .handled : .ignored }
                .onKeyPress(.rightArrow) { handlePopupKey(.right) ? .handled : .ignored }
        } else {
            ScrollViewReader { proxy in
                popupContent
                    .onAppear {
                        (popupWindow?.focusTargetView as? PopupHostingView)?.onVenturaKey = handlePopupKey
                    }
                    .onDisappear {
                        (popupWindow?.focusTargetView as? PopupHostingView)?.onVenturaKey = nil
                    }
                    .onValueChange(of: scrollTarget) { _, target in
                        guard let target else { return }
                        let top = target == listTopAnchorID || scrollUp
                        proxy.scrollTo(target, anchor: top ? .top : .bottom)
                        scrollTarget = nil
                        scrollUp = false
                        if target == listTopAnchorID { commitPendingFilter() }
                    }
            }
        }
    }

    var body: some View {
        keyboardContent
        .onValueChange(of: updater.phase) { _, phase in
            if case .failed(let message) = phase {
                showToast("更新失败：\(message)", icon: "exclamationmark.triangle.fill")
            }
        }
        .onAppear {
            Perf.instant("swift", "popup.content_appear",
                         data: backend.items.isEmpty ? "empty" : "rows")
            selectedIndex = backend.items.isEmpty ? 0 : 1
            mouseSelectedItemId = nil
            updateBadge.refreshIfStale()
            let preserveForRetry = queueManager.consumePendingBatchRetryOnOpen()
            if queueManager.hasItems && !preserveForRetry {
                queueManager.clear()
            }
            searchText = ""
            effectiveSearchText = ""
            searchResults = []
            searchResultsGeneration &+= 1
            searchTask?.cancel()
            searchTask = nil
            filterMode = FilterTabOrder.initialSelection
            selectedTag = nil
            pinnedPasteAnchor = nil
            pendingFilterMode = nil
            filterSwitchGeneration &+= 1
            showPreview = false
            previewOpenTask?.cancel()
            previewOpenTask = nil
            hoverPreviewSource = nil
            keyboardPreviewTargetId = nil
            selectedRowAnchor = nil
            sidePreviewAutoHideTask?.cancel()
            sidePreviewAutoHideTask = nil
            scrollTarget = nil
            contextMenuArmed = false
            pendingContextMenuRequest = nil
            pendingQuickSlotAnchor = nil
            displayMemoBox.memo = nil
            editingItemId = nil
            editingText = ""
            rowsReadyForAnimation = false
            popupWindow?.setContentScale(1.04)
            isDismissing = false
            toastDismissTask?.cancel()
            toastDismissTask = nil
            toastMessage = nil
            isControlPressed = NSEvent.modifierFlags.contains(.control)
            let commandSides = QuickSlotKeyMap.commandSides(
                rawFlags: CGEventSource.flagsState(.combinedSessionState).rawValue
            )
            isCommandPressed = commandSides.left
            isRightCommandPressed = commandSides.right

            let openDuration = 0.22
            popupWindow?.animateContentScale(to: 1.0, response: openDuration, damping: 0.85)

            DispatchQueue.main.asyncAfter(deadline: .now() + openDuration + 0.05) {
                self.rowsReadyForAnimation = true
                if self.backend.items.isEmpty {
                    self.isContainerFocused = true
                } else if self.selectedIndex == 0 {
                    self.isSearchFocused = true
                } else {
                    self.isContainerFocused = true
                }
            }
        }
        .onDisappear {
            QuickSlotDialWindow.shared.hide()
            isSearchFocused = false
            isContainerFocused = false
            closePreview()
            isDismissing = false
            toastDismissTask?.cancel()
            toastDismissTask = nil
            toastMessage = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: popupWillDismissNotification)) { _ in
            QuickSlotDialWindow.shared.hide()
            isPopupPinned = false
            closeHoverPreview()
            popupWindow?.animateContentScale(to: 1.04, response: 0.1, damping: 1)
            withAnimation(ReduceMotion.animation(.easeIn(duration: 0.1))) {
                isDismissing = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: popupPinnedResignKeyNotification)) { _ in
            closePreview()
            isControlPressed = false
            isCommandPressed = false
            isRightCommandPressed = false
            refreshQuickSlotDial()
        }
        .onReceive(NotificationCenter.default.publisher(for: popupDidScrollNotification)) { _ in
            closeHoverPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: popupWillMoveNotification)) { _ in
            closePreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in
            closeHoverPreview()
        }
        .onReceive(NotificationCenter.default.publisher(for: popupCancelDismissNotification)) { _ in
            isPopupPinned = popupWindow?.isPinned ?? false
            popupWindow?.animateContentScale(to: 1.0, response: 0.15, damping: 1)
            withAnimation(ReduceMotion.animation(.easeOut(duration: 0.15))) {
                isDismissing = false
            }
            if selectedIndex == 0 {
                isSearchFocused = true
            } else {
                isContainerFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: escapeKeyNotification)) { _ in
            handleEscape()
        }
        .onReceive(NotificationCenter.default.publisher(for: controlKeyNotification)) { note in
            let pressed = (note.object as? Bool) ?? NSEvent.modifierFlags.contains(.control)
            if pressed != isControlPressed {
                withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.15))) {
                    isControlPressed = pressed
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: deleteKeyNotification)) { _ in
            guard editingItemId == nil else { return }
            let itemIndex: Int
            if selectedIndex > 0 {
                itemIndex = selectedIndex - 1
            } else if !displayItems.isEmpty {
                itemIndex = 0
            } else {
                return
            }
            deleteItem(at: itemIndex)
        }
        .onReceive(NotificationCenter.default.publisher(for: commandKeyNotification)) { note in
            let pressed = (note.object as? Bool) ?? NSEvent.modifierFlags.contains(.command)
            if pressed != isCommandPressed {
                withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.15))) {
                    isCommandPressed = pressed
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: rightCommandKeyNotification)) { note in
            let pressed = (note.object as? Bool) ?? false
            if pressed != isRightCommandPressed {
                withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.15))) {
                    isRightCommandPressed = pressed
                }
            }
            refreshQuickSlotDial()
        }
        .onValueChange(of: backend.slotByEntryId) { _, _ in
            refreshQuickSlotDial()
            guard let anchor = pendingQuickSlotAnchor else { return }
            pendingQuickSlotAnchor = nil
            restoreSelection(anchor)
        }
        .onValueChange(of: backend.itemsGeneration) { _, _ in
            guard let anchor = pinnedPasteAnchor else { return }
            pinnedPasteAnchor = nil
            mouseSelectedItemId = anchor
            restoreSelection(anchor)
        }
        .onValueChange(of: showPreview) { _, _ in
            refreshQuickSlotDial()
        }
        .onValueChange(of: editingItemId) { _, _ in
            refreshQuickSlotDial()
        }
        .onReceive(NotificationCenter.default.publisher(for: rightCommandNumberNotification)) { note in
            guard !isDismissing, editingItemId == nil, !showPreview,
                  let slot = note.object as? Int, slot >= 1, slot <= 9 else { return }
            let itemIndex: Int
            if selectedIndex > 0 {
                itemIndex = selectedIndex - 1
            } else if !displayItems.isEmpty {
                itemIndex = 0
                selectedIndex = 1
            } else {
                return
            }
            guard itemIndex < displayItems.count else { return }
            applyQuickSlotChange(item: displayItems[itemIndex], slot: slot)
        }
        .onReceive(NotificationCenter.default.publisher(for: commandNumberNotification)) { note in
            guard editingItemId == nil,
                  let number = note.object as? Int,
                  number >= 1 && number <= displayItems.count else { return }
            selectItem(at: number - 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: focusSearchNotification)) { _ in
            selectedIndex = 0
        }
        .onReceive(NotificationCenter.default.publisher(for: queueToggleNotification)) { _ in
            guard selectedIndex > 0, !isDismissing, editingItemId == nil else { return }
            guard PasteDeliveryMode.current == .keystroke else {
                showToast("当前为「仅复制到剪贴板」模式，无需粘贴队列",
                          icon: "doc.on.clipboard")
                return
            }
            let itemIndex = selectedIndex - 1
            guard itemIndex < displayItems.count else { return }
            let item = displayItems[itemIndex]
            closeHoverPreview()
            withAnimation(AppleMotion.snappy) {
                queueManager.toggle(item)
            }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
            onboarding.record(.queueToggled)
        }
        .onReceive(NotificationCenter.default.publisher(for: focusSearchAndBackspaceNotification)) { _ in
            selectedIndex = 0
            if !searchText.isEmpty {
                searchText.removeLast()
            }
            DispatchQueue.main.async {
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                   editor.isEditable {
                    let end = editor.string.count
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: undoKeyNotification)) { _ in
            performUndo()
        }
        .onReceive(NotificationCenter.default.publisher(for: popupContextMenuNotification)) { note in
            guard let request = note.object as? PopupContextMenuRequest else { return }
            pendingContextMenuRequest = request
            contextMenuArmed = true
        }
        .onReceive(NotificationCenter.default.publisher(for: startInlineEditNotification)) { _ in
            if selectedIndex > 0 {
                let itemIdx = selectedIndex - 1
                if itemIdx < displayItems.count {
                    startInlineEditing(for: displayItems[itemIdx])
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: pinKeyNotification)) { _ in
            guard !isDismissing, editingItemId == nil else { return }
            if pinPreviewedImage() { return }
            guard selectedIndex > 0 else { return }
            _ = pinSelectedImage()
        }
        .onReceive(NotificationCenter.default.publisher(for: favoriteToggleNotification)) { _ in
            let anchorId = selectedItemId
            if selectedIndex > 0 {
                let itemIdx = selectedIndex - 1
                if itemIdx < displayItems.count {
                    let item = displayItems[itemIdx]
                    let isFav = backend.favoriteIds.contains(item.id)
                    if backend.toggleFavorite(item.id) {
                        showToast(!isFav ? "已加入收藏" : "已取消收藏", icon: !isFav ? "star.fill" : "star.slash.fill")
                        if isFav, filterMode == .favorites {
                            if popupWindow?.previewPanel?.itemId == item.id { closePreview() }
                            if popupWindow?.hoverPreviewPanel?.itemId == item.id { closeHoverPreview() }
                        }
                    } else {
                        showToast("收藏失败，请重试", icon: "exclamationmark.triangle.fill")
                    }
                }
            }
            restoreSelection(anchorId)
        }
        .onReceive(NotificationCenter.default.publisher(for: arrowKeyFromSearchNotification)) { note in
            guard let direction = note.object as? String else { return }
            switchFilterTab(direction: direction)
        }
        .onReceive(NotificationCenter.default.publisher(for: popupSwipeNotification)) { note in
            guard let direction = note.object as? String else { return }
            switchFilterTab(direction: direction)
        }
        .onValueChange(of: favoriteTags) { _, tags in
            if let selectedTag, !tags.contains(selectedTag) {
                self.selectedTag = nil
            }
        }
        .onValueChange(of: filterMode) { _, _ in
            selectedTag = nil
            pinnedPasteAnchor = nil
            mouseSelectedItemId = nil
            commitPendingInlineEdit()
            closePreview()
            if selectedIndex != 0 {
                selectedIndex = displayItems.isEmpty ? 0 : 1
            }
        }
        .onValueChange(of: searchText) { _, newValue in
            commitPendingInlineEdit(restoreFocus: false)
            closeHoverPreview()
            selectedIndex = 0
            if !newValue.isEmpty { onboarding.record(.searched) }
            searchTask?.cancel()
            if newValue.isEmpty {
                withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.25))) {
                    effectiveSearchText = ""
                }
                searchResults = []
                searchResultsGeneration &+= 1
                scrollTarget = scrollTargetForItem(at: 0)
                return
            }

            let hasCJK = newValue.unicodeScalars.contains { $0.value > 0x2E80 }
            let debounceNs: UInt64 = hasCJK ? 150_000_000 : 80_000_000

        let query = newValue
        let perfSearch = PerfSpan.start("swift", "search.end_to_end")
        searchTask = Task { [items = backend.items] in
            do {
                try await Task.sleep(nanoseconds: debounceNs)
                try Task.checkCancellation()

                let filtered: [ClipboardItem] = await Task.detached(priority: .userInitiated) { [items, backend, query] in
                    guard !Task.isCancelled else { return [ClipboardItem]() }
                    let perfFilter = PerfSpan.start("swift", "search.filter")
                    let matchIDs = backend.searchIds(query)
                    let result = Self.filterMatches(items, ids: matchIDs, query: query)
                    perfFilter?.val = Int64(result.count)
                    perfFilter?.end()
                    return result
                }.value

                try Task.checkCancellation()

                await MainActor.run {
                    guard !Task.isCancelled, self.searchText == query else { return }
                    perfSearch?.val = Int64(filtered.count)
                    perfSearch?.data = hasCJK ? "cjk" : "ascii"
                    perfSearch?.end()
                    withAnimation(ReduceMotion.animation(.easeInOut(duration: 0.25))) {
                        effectiveSearchText = query
                        searchResults = filtered
                        searchResultsGeneration &+= 1
                    }
                    if selectedIndex == 0 {
                        scrollTarget = scrollTargetForItem(at: 0)
                    }
                }
            } catch {
                return
            }
        }
        }
        .onValueChange(of: selectedItemId) { _, newValue in
            if mouseSelectedItemId != newValue {
                mouseSelectedItemId = nil
            }
            if let target = keyboardPreviewTargetId, target != newValue {
                if let newValue,
                   let index = displayItems.firstIndex(where: { $0.id == newValue }) {
                    scheduleKeyboardPreview(forItemAt: index)
                } else {
                    closeHoverPreview()
                }
            }
        }
        .onValueChange(of: selectedIndex) { _, newValue in
            if newValue == 0 && !backend.items.isEmpty {
                isSearchFocused = true
                isContainerFocused = false
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                    let end = editor.string.count
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            } else {
                isSearchFocused = false
                isContainerFocused = true
                if #unavailable(macOS 14.0), editingItemId == nil, let window = popupWindow {
                    window.makeFirstResponder(window.focusTargetView)
                }
            }
        }
    }

    nonisolated private static func filterMatches(_ items: [ClipboardItem], ids: Set<Int>, query: String) -> [ClipboardItem] {
        var matcher = DayLabelMatcher()
        return items.filter { item in
            ids.contains(item.id) || matcher.matches(timestamp: item.timestamp, query: query)
        }
    }

    func refreshSearchResults() {
        guard !effectiveSearchText.isEmpty else { return }
        searchResults = Self.filterMatches(backend.items, ids: backend.searchIds(effectiveSearchText), query: effectiveSearchText)
        searchResultsGeneration &+= 1
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(selectedIndex == 0 ? Color(nsColor: .controlAccentColor) : theme.popupMutedText)
                .scaleEffect(selectedIndex == 0 ? ReduceMotion.scale(1.08) : 1.0)
                .animation(AppleMotion.snappy, value: selectedIndex == 0)

            TextField("搜索", text: $searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .font(.system(size: 12.5))
                .foregroundColor(theme.popupPrimaryText)
                .onSubmit {
                    if !displayItems.isEmpty {
                        selectItem(at: 0, asPath: NSEvent.modifierFlags.contains(.shift))
                    }
                }

            if !searchText.isEmpty {
                Button(action: { searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(theme.popupMutedText)
                }
                .buttonStyle(AppleTactileButtonStyle(scale: 0.90))
                .transition(ReduceMotion.transition(.scale(scale: 0.85).combined(with: .opacity)))
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.popupSearchBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    selectedIndex == 0
                        ? Color(nsColor: .controlAccentColor)
                        : theme.popupRowBorder,
                    lineWidth: selectedIndex == 0 ? 2.0 : 1.0
                )
        )
        .animation(AppleMotion.snappy, value: selectedIndex == 0)
        .onTapGesture {
            selectedIndex = 0
            isSearchFocused = true
        }
        .animation(ReduceMotion.animation(.easeOut(duration: 0.15)), value: searchText.isEmpty)
        .reportSpotlightFrame(.searchField, active: onboarding.isActive)
    }

    private func emptyMessageView(icon: String, title: String, offersNewText: Bool = false) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundColor(theme.popupSecondaryText)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(theme.popupPrimaryText)
            if offersNewText { newFavoriteTextButton }
            Spacer()
        }
        .transition(.opacity)
    }

    private var filterModeTabs: some View {
        HStack(spacing: 8) {
            FilterTabStrip(order: $tabOrder, hidden: $hiddenTabs, selected: filterMode) { mode in
                switchToFilterTab(mode)
            }
            menuBarHintChip
            updateBadgeButton
            if filterMode == .favorites {
                topBarButton(icon: "plus", help: "新建文本") { createFavoriteText() }
            }
            popupPinButton
        }
        .padding(.vertical, 2)
        .background(WindowDragArea())
        .animation(AppleMotion.snappy, value: filterMode)
        .animation(AppleMotion.snappy, value: showsMenuBarHint)
    }

    private var popupPinButton: some View {
        topBarButton(icon: isPopupPinned ? "pin.fill" : "pin",
                     help: isPopupPinned ? "取消临时置顶，失去焦点后自动关闭" : "临时置顶，切换应用或粘贴后保持打开",
                     isActive: isPopupPinned) {
            popupWindow?.setPinned(!isPopupPinned)
            isPopupPinned = popupWindow?.isPinned ?? false
        }
        .accessibilityLabel("临时置顶")
        .accessibilityValue(isPopupPinned ? "已开启" : "已关闭")
    }

    private func topBarButton(icon: String,
                              help: String,
                              isActive: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isActive ? .white : theme.popupFilterTabInactive)
                .frame(width: 24, height: 24)
                .background(isActive ? Color(nsColor: .controlAccentColor) : theme.popupFilterTabBackground,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(AppleTactileButtonStyle(scale: 0.92))
        .focusable(false)
        .help(help)
        .accessibilityLabel(help)
    }

    private var showsUpdateBadge: Bool {
        switch updater.phase {
        case .downloading, .installing: return true
        default: return updateBadge.latestVersion != nil
        }
    }

    private var showsMenuBarHint: Bool {
        !showMenuBarIcon && !menuBarHintDismissed
    }

    @ViewBuilder
    private var menuBarHintChip: some View {
        if showsMenuBarHint {
            MenuBarHintChip(
                help: "CopyAttach 的菜单栏图标已关闭，点击「恢复」即可重新显示；也可以在偏好设置 → 通用中调整",
                isCompact: showsUpdateBadge,
                onRestore: restoreMenuBarIcon,
                onDismiss: dismissMenuBarHint
            )
            .transition(ReduceMotion.transition(.opacity.combined(with: .scale(scale: 0.94))))
        }
    }

    private func restoreMenuBarIcon() {
        withAnimation(AppleMotion.snappy) {
            showMenuBarIcon = true
            menuBarHintDismissed = false
        }
        showToast("菜单栏图标已恢复", icon: "menubar.rectangle")
    }

    private func dismissMenuBarHint() {
        withAnimation(AppleMotion.snappy) {
            menuBarHintDismissed = true
        }
    }

    @ViewBuilder
    private var updateBadgeButton: some View {
        if case .downloading(let progress) = updater.phase {
            updateStatus(Text("下载中 \(Int((progress * 100).rounded()))%"))
        } else if case .installing = updater.phase {
            updateStatus(Text("安装中…"))
        } else if let version = updateBadge.latestVersion {
            Button {
                updater.startDownload(version: version)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10, weight: .semibold))
                    Text("v\(version)")
                        .font(.system(size: 11, weight: .bold))
                        .monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(theme.popupUpdateBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(AppleTactileButtonStyle(scale: 0.94))
            .focusable(false)
            .accessibilityLabel("更新至 v\(version)")
        }
    }

    private func updateStatus(_ text: Text) -> some View {
        text.font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(theme.popupSecondaryText)
            .lineLimit(1)
            .fixedSize()
            .frame(minWidth: 76, alignment: .trailing)
            .padding(.trailing, 6)
            .frame(height: 24)
    }

    @ViewBuilder
    private var filterPageContent: some View {
        if displayItems.isEmpty && !effectiveSearchText.isEmpty {
            emptyMessageView(icon: "magnifyingglass", title: "无匹配结果")
        } else if displayItems.isEmpty && filterMode == .favorites {
            emptyMessageView(icon: "star.slash", title: "暂无收藏", offersNewText: true)
        } else if displayItems.isEmpty && filterMode == .slots {
            emptyMessageView(icon: "command.square", title: "暂无快捷槽位")
        } else if displayItems.isEmpty && filterMode == .image {
            emptyMessageView(icon: "photo", title: "暂无图片")
        } else if displayItems.isEmpty && filterMode == .text {
            emptyMessageView(icon: "doc.text", title: "暂无文本")
        } else if displayItems.isEmpty && filterMode == .remarks {
            emptyMessageView(icon: "tag.slash", title: "暂无备注")
        } else {
            VStack(spacing: 4) {
                itemsList
                bottomBar
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var positionedList: some View {
        if #available(macOS 14.0, *) {
            itemsListScrollView
                .scrollPosition(id: $scrollTarget)
        } else {
            itemsListScrollView
        }
    }

    private var itemsList: some View {
        positionedList
            .onValueChange(of: selectedIndex) { oldValue, newValue in
                Perf.instant("swift", "nav.applied", data: String(newValue))
                if newValue == 0 {
                    selectedRowAnchor = nil
                    if showPreview {
                        closePreview()
                    } else {
                        closeHoverPreview()
                    }
                    return
                }
                let itemIndex = newValue - 1
                let items = displayItems
                if items.indices.contains(itemIndex) {
                    let item = items[itemIndex]
                    if mouseSelectedItemId != item.id {
                        let movingUp = newValue < oldValue
                        if #available(macOS 14.0, *) {
                            scrollTarget = scrollTargetForItem(at: itemIndex, movingUp: movingUp)
                        } else {
                            scrollUp = movingUp
                            scrollTarget = movingUp ? scrollTargetForItem(at: itemIndex, movingUp: true) : item.id
                        }
                    }
                    if hoverPreviewSource == .keyboard, keyboardPreviewTargetId != item.id {
                        closeHoverPreview()
                    }
                    updatePreviewContent(item: item)
                }
            }
            .reportSpotlightFrame(.list, active: onboarding.isActive, hasSelectedRow: selectedIndex > 0)
    }

    private static var rowChangeTransition: AnyTransition {
        ReduceMotion.transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    private var itemsListScrollView: some View {
        ScrollView {
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: 0)
                    .id(listTopAnchorID)
                LazyVStack(spacing: 3, pinnedViews: [.sectionHeaders]) {
                    let queueOrderByID = queueManager.orderMap
                    let canToggleQueue = PasteDeliveryMode.current == .keystroke
                    ForEach(popupSections) { section in
                        Section {
                            ForEach(section.rows, id: \.id) { row in
                                let index = row.index
                                let item = row.item
                                let shortcut: String? = isCommandPressed && index < 9 ? "⌘\(index + 1)" : nil
                                let isSelectedRow = selectedIndex == index + 1
                                let spotlightRowArmed = onboarding.isActive && isSelectedRow
                                let dialRowArmed = isRightCommandPressed && isSelectedRow
                                let anchorRowArmed = isSelectedRow && (keyboardPreviewTargetId != nil || hoverPreviewSource == .keyboard)
                                ItemRowView(
                                    item: item,
                                    isSelected: isSelectedRow,
                                    isDeleteModifierPressed: isControlPressed,
                                    shortcutHint: shortcut,
                                    queueOrder: queueOrderByID[item.id],
                                    canToggleQueue: canToggleQueue,
                                    isFavorite: backend.favoriteIds.contains(item.id),
                                    quickSlot: backend.slotByEntryId[item.id],
                                    tags: backend.tagsByEntryId[item.id] ?? [],
                                    isEditingRemark: editingItemId == item.id,
                                    editingText: $editingText,
                                    searchQuery: effectiveSearchText,
                                    onToggleQueue: { toggleQueue(item) },
                                    onCommitRemark: { newText in
                                        commitInlineEditing(entryId: item.id, newText: newText)
                                    },
                                    onCancelRemark: {
                                        cancelInlineEditing()
                                    },
                                    onHoverChange: { hovering, rect, moved in
                                        handleRowHover(item: item, hovering: hovering,
                                                       screenRect: rect, moved: moved)
                                    },
                                    selectionNamespace: selectionNamespace
                                )
                                .equatable()
                                .onDrag({
                                    dragProvider(item: item, batch: batchDragPlan(for: item))
                                }, preview: {
                                    let plan = batchDragPlan(for: item)
                                    DragChip(item: plan?.payload ?? item, count: plan?.count ?? 1)
                                })
                                .contentShape(Rectangle())
                                .onTapGesture { activateRow(index: index, item: item) }
                                .background {
                                    if contextMenuArmed || spotlightRowArmed || dialRowArmed || anchorRowArmed {
                                        GeometryReader { geo in
                                            let frame = geo.frame(in: .global)
                                            Color.clear
                                                .preference(
                                                    key: RowFramePreferenceKey.self,
                                                    value: contextMenuArmed ? [item.id: frame] : [:]
                                                )
                                                .preference(
                                                    key: SpotlightFramePreferenceKey.self,
                                                    value: spotlightRowArmed
                                                        ? SpotlightGeometry(frames: [.selectedRow: frame])
                                                        : SpotlightGeometry()
                                                )
                                                .preference(
                                                    key: QuickSlotDialAnchorPreferenceKey.self,
                                                    value: dialRowArmed ? frame : .null
                                                )
                                                .preference(
                                                    key: SelectedRowAnchorPreferenceKey.self,
                                                    value: anchorRowArmed ? SelectedRowAnchor(entryId: item.id, rect: frame) : nil
                                                )
                                        }
                                    }
                                }
                                .id(item.id)
                                .transition(Self.rowChangeTransition)
                            }
                        } header: {
                            if section.showsHeader {
                                DateSeparatorView(timestamp: section.timestamp)
                                    .padding(.top, section.isFirst ? 2 : 8)
                                    .padding(.bottom, 1)
                                    .background {
                                        Rectangle()
                                            .fill(Color.black)
                                            .blendMode(.destinationOut)
                                    }
                                    .id(section.id)
                                    .transition(Self.rowChangeTransition)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .compositingGroup()
            .padding(.all, 2)
            .animation(ReduceMotion.animation(.spring(response: 0.18, dampingFraction: 0.82, blendDuration: 0)),
                       value: selectedIndex)
            .animation(rowsReadyForAnimation
                       ? ReduceMotion.animation(.spring(response: 0.28, dampingFraction: 0.82, blendDuration: 0))
                       : nil,
                       value: backend.itemsGeneration)
        }
        .onPreferenceChange(RowFramePreferenceKey.self) { frames in
            guard contextMenuArmed, let request = pendingContextMenuRequest else { return }
            contextMenuArmed = false
            pendingContextMenuRequest = nil
            resolveContextMenu(frames: frames, request: request)
        }
        .onPreferenceChange(QuickSlotDialAnchorPreferenceKey.self) { frame in
            let next = frame.isNull ? CGRect.null : frame
            if next != dialAnchor {
                dialAnchor = next
            }
            refreshQuickSlotDial()
        }
        .onPreferenceChange(SelectedRowAnchorPreferenceKey.self) { anchor in
            if selectedRowAnchor != anchor {
                selectedRowAnchor = anchor
            }
            handleSelectedRowAnchorUpdate(anchor)
        }
        .background(theme.popupRowDefault)
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(theme.popupRowBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var popupSections: [PopupSection] { currentDisplayMemo.sections }

    private func activateRow(index: Int, item: ClipboardItem) {
        guard !isDismissing else { return }
        if editingItemId == item.id { return }
        if editingItemId != nil {
            commitPendingInlineEdit()
            return
        }
        if queueManager.hasItems {
            mouseSelectedItemId = nil
            closeHoverPreview()
            guard PasteDeliveryMode.current == .keystroke else { return }
            withAnimation(AppleMotion.snappy) {
                queueManager.toggle(item)
            }
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
            onboarding.record(.queueToggled)
            return
        }
        let items = displayItems
        guard items.indices.contains(index), items[index].id == item.id else { return }
        if !singleClickUsesItem && (mouseSelectedItemId != item.id || selectedIndex != index + 1) {
            pinnedPasteAnchor = nil
            if hoverPreviewSource == .keyboard {
                if hoverPreviewEntryId == item.id {
                    hoverPreviewSource = .mouse
                    keyboardPreviewTargetId = nil
                } else {
                    closeHoverPreview()
                }
            } else {
                keyboardPreviewTargetId = nil
            }
            selectedIndex = index + 1
            mouseSelectedItemId = item.id
            return
        }
        mouseSelectedItemId = nil
        selectItem(at: index)
    }

    private func toggleQueue(_ item: ClipboardItem) {
        closeHoverPreview()
        withAnimation(AppleMotion.snappy) {
            queueManager.toggle(item)
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
        onboarding.record(.queueToggled)
    }

    func scrollTargetForItem(at itemIndex: Int, movingUp: Bool = false) -> Int? {
        let items = displayItems
        guard itemIndex >= 0, itemIndex < items.count else { return nil }
        if filterMode == .slots { return items[itemIndex].id }
        let hasSeparator = itemIndex == 0
            || !DayGroup.isSameDay(items[itemIndex - 1].timestamp, items[itemIndex].timestamp)
        if hasSeparator {
            return DayGroup.separatorID(for: items[itemIndex].timestamp)
        }
        if movingUp {
            let previousIndex = itemIndex - 1
            let previousStartsDay = previousIndex == 0
                || !DayGroup.isSameDay(items[previousIndex - 1].timestamp, items[previousIndex].timestamp)
            if previousStartsDay {
                return DayGroup.separatorID(for: items[previousIndex].timestamp)
            }
            return items[previousIndex].id
        }
        return items[itemIndex].id
    }

    private var queueBottomBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "list.number")
                    .font(.system(size: 10, weight: .bold))
                Text("已选 \(queueManager.totalCount) 项")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundColor(Color(nsColor: .controlAccentColor))
            .allowsHitTesting(false)

            Spacer()

            Group {
                if queueManager.hasItems {
                    Text("拖拽发送")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(theme.popupPrimaryText)
                    Text("·")
                        .foregroundColor(theme.popupMutedText)
                }
                Text("单击行或 ⌘C 勾选")
                    .font(.system(size: 9.5))
                    .foregroundColor(theme.popupMutedText)
            }
            .allowsHitTesting(false)
            queueBarButton(title: "开始",
                           icon: "play.fill",
                           primary: true,
                           help: "开始顺序粘贴（⏎）") {
                startPasteQueue()
            }
            queueBarButton(title: "清空",
                           icon: "xmark",
                           primary: false,
                           help: "清空粘贴队列（⎋）") {
                withAnimation(AppleMotion.snappy) {
                    queueManager.cancel()
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(WindowDragArea())
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(nsColor: .controlAccentColor).opacity(0.12))
        )
    }

    private func queueBarButton(title: String,
                                icon: String,
                                primary: Bool,
                                help: String,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 8, weight: .bold))
                Text(title)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundColor(primary ? Color.white : theme.popupPrimaryText)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule().fill(primary
                               ? Color(nsColor: .controlAccentColor)
                               : theme.popupTagBackground)
            )
            .overlay(
                Capsule().strokeBorder(primary ? Color.clear : theme.popupRowBorder,
                                       lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(AppleTactileButtonStyle(scale: 0.92))
        .help(help)
    }

    private var bottomBar: some View {
        Group {
            if queueManager.hasItems {
                queueBottomBar
            } else {
                normalBottomBar
            }
        }
    }

    private var normalBottomBar: some View {
        let memo = currentDisplayMemo
        return HStack(spacing: 0) {
            Text("\(memo.items.count)")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(theme.popupSecondaryText)
                .contentTransition(ReduceMotion.isOn ? .identity : .numericText())
                .animation(ReduceMotion.animation(.easeOut(duration: 0.18)), value: memo.items.count)
            Text(" 项")
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(theme.popupSecondaryText)
            if !effectiveSearchText.isEmpty {
                Text("/ \(backend.items.count) 项")
                    .font(.system(size: 10))
                    .foregroundColor(theme.popupMutedText)
            }
            Text(" · ")
                .font(.system(size: 10))
                .foregroundColor(theme.popupMutedText)
            Text("\(memo.textCount) 文本")
                .font(.system(size: 10))
                .foregroundColor(theme.popupMutedText)
            Text("\(memo.imageCount) 图片")
                .font(.system(size: 10))
                .foregroundColor(theme.popupMutedText)

            Spacer()

            if isRightCommandPressed {
                shortcutHint(key: "右⌘1~9", label: "绑定/解绑槽位")
            } else if isCommandPressed {
                if PasteDeliveryMode.current == .keystroke {
                    shortcutHint(key: "⌘C", label: "批量入队/发送")
                }
                shortcutHint(key: "⌘左1~9", label: "快速选择")
                shortcutHint(key: "⌘Z", label: "撤销")
            } else {
                shortcutHint(key: "⌘P", label: "钉图")
                shortcutHint(key: "⌥P", label: "收藏")
                shortcutHint(key: "Space", label: "预览")
                shortcutHint(key: "⌃⌫", label: "删除")
                shortcutHint(key: "⌘Z", label: "撤销")
                shortcutHint(key: "右⌘1~9", label: "槽位")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .overlay(WindowDragArea())
    }

    private func shortcutHint(key: String, label: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(theme.popupPrimaryText)
            Text(label)
                .font(.system(size: 9))
                .foregroundColor(theme.popupSecondaryText)
        }
        .padding(.leading, 4)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "clipboard")
                .font(.system(size: 44))
                .foregroundColor(theme.popupDimText)
            Text("剪贴板记录为空")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(theme.popupPrimaryText)
            Text("复制文本或图片后将自动出现在这里")
                .font(.system(size: 12))
                .foregroundColor(theme.popupMutedText)
            newFavoriteTextButton
            if showsMenuBarHint {
                menuBarHintChip
                    .padding(.top, 4)
            }
            Spacer()
        }
        .transition(.opacity)
    }
}
