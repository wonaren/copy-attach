import AppKit
import SwiftUI

struct FavoriteTextDraft: Equatable {
    var text = ""
    var remark = ""
    var tags: [String] = []

    static let maxTagScalars = 24

    static func parseTags(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { rawTag in
                var cleaned = rawTag
                while cleaned.hasPrefix("#") || cleaned.hasPrefix("＃") {
                    cleaned.removeFirst()
                }
                return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func validateTags(_ tags: [String]) -> String? {
        for tag in tags {
            if tag.unicodeScalars.count > maxTagScalars {
                let prefix = String(tag.prefix(10))
                return "标签「\(prefix)…」超过 \(maxTagScalars) 字"
            }
            if tag.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                return "标签不能包含控制字符"
            }
        }
        return nil
    }

    static func validateRemark(_ remark: String) -> String? {
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.unicodeScalars.count > ClipboardBackend.maxCustomLabelScalars {
            return "备注超过 \(ClipboardBackend.maxCustomLabelScalars) 字"
        }
        if trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            return "备注不能包含控制字符"
        }
        return nil
    }
}

@MainActor
final class PopupSheetSession {
    private weak var parent: HistoryPopupWindow?
    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var outsideLocalMonitor: Any?
    private var outsideGlobalMonitor: Any?
    private var closeObserver: NSObjectProtocol?
    private var isSheet = false
    private var finished = false
    private let onFinished: () -> Void

    private init(parent: HistoryPopupWindow, onFinished: @escaping () -> Void) {
        self.parent = parent
        self.onFinished = onFinished
    }

    static func present<Content: View>(
        size: NSSize,
        over popup: HistoryPopupWindow,
        canDismissOnOutsideClick: @escaping @MainActor () -> Bool,
        onSubmitShortcut: @escaping @MainActor () -> Void,
        submitOnPlainReturn: Bool = false,
        content: @escaping (@escaping @MainActor () -> Void) -> Content,
        onFinished: @escaping @MainActor () -> Void
    ) -> PopupSheetSession {
        let session = PopupSheetSession(parent: popup, onFinished: onFinished)
        let useNativeSheet = !ReduceMotion.isOn
        session.isSheet = useNativeSheet

        let style: NSWindow.StyleMask = useNativeSheet
            ? [.titled, .fullSizeContentView]
            : [.titled, .closable, .fullSizeContentView]
        let origin = Self.clampedOrigin(size: size, over: popup)
        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        panel.title = "CopyAttach"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = NSColor(white: 0, alpha: 0.001)
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if !useNativeSheet {
            panel.level = NSWindow.Level(rawValue: popup.level.rawValue + 1)
            panel.animationBehavior = .none
        }

        let dismiss: @MainActor () -> Void = { [weak session] in
            session?.dismiss()
        }
        let hosting = NSHostingView(rootView: AnyView(content(dismiss).withAppTheme()))
        hosting.safeAreaRegions = []

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        let material = NSVisualEffectView(frame: container.bounds)
        material.material = .underWindowBackground
        material.blendingMode = .behindWindow
        material.state = .active
        material.autoresizingMask = [.width, .height]
        container.addSubview(material)
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        panel.contentView = container
        session.panel = panel

        session.installMonitors(
            panel: panel,
            parent: popup,
            canDismissOnOutsideClick: canDismissOnOutsideClick,
            onSubmitShortcut: onSubmitShortcut,
            submitOnPlainReturn: submitOnPlainReturn
        )

        popup.isPresentingModalPanel = true
        popup.activeSheetSession = session

        NSApp.activate(ignoringOtherApps: true)
        if useNativeSheet {
            popup.beginSheet(panel) { _ in
                MainActor.assumeIsolated {
                    session.completeDismissal()
                }
            }
            panel.makeKey()
        } else {
            session.closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: panel,
                queue: .main
            ) { [weak session] _ in
                MainActor.assumeIsolated {
                    session?.completeDismissal()
                }
            }
            panel.orderFrontRegardless()
            panel.makeKey()
        }

        return session
    }

    private static func clampedOrigin(size: NSSize, over popup: NSWindow) -> NSPoint {
        let screen = popup.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let idealX = popup.frame.midX - size.width / 2
        let idealY = popup.frame.midY - size.height / 2
        let x = max(visible.minX + 12, min(idealX, visible.maxX - size.width - 12))
        let y = max(visible.minY + 12, min(idealY, visible.maxY - size.height - 12))
        return NSPoint(x: x, y: y)
    }

    private func installMonitors(
        panel: NSPanel,
        parent: HistoryPopupWindow,
        canDismissOnOutsideClick: @escaping @MainActor () -> Bool,
        onSubmitShortcut: @escaping @MainActor () -> Void,
        submitOnPlainReturn: Bool
    ) {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak panel] event in
            guard let self, let panel, event.window === panel else { return event }
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() {
                return event
            }
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self.dismiss() }
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                let hasCommand = event.modifierFlags.contains(.command)
                let noModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                if hasCommand || (submitOnPlainReturn && noModifiers) {
                    MainActor.assumeIsolated { onSubmitShortcut() }
                    return nil
                }
            }
            return event
        }

        outsideLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak panel, weak parent] event in
            guard let self, let panel else { return event }
            if event.window === panel { return event }
            if let eventWindow = event.window {
                if eventWindow is NSOpenPanel || eventWindow is NSSavePanel { return event }
                let className = String(describing: type(of: eventWindow))
                if className.contains("Menu") || className.contains("Popover") { return event }
            }
            let allowDismiss = MainActor.assumeIsolated { canDismissOnOutsideClick() }
            if event.window === parent {
                if allowDismiss {
                    DispatchQueue.main.async { [weak self] in
                        self?.dismiss()
                    }
                } else {
                    MainActor.assumeIsolated {
                        panel.makeKey()
                        NSSound.beep()
                    }
                }
                return nil
            }
            guard allowDismiss else { return event }
            DispatchQueue.main.async { [weak self] in
                self?.dismiss()
            }
            return event
        }

        outsideGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, canDismissOnOutsideClick() else { return }
                self.dismiss()
            }
        }
    }

    func dismiss(immediately: Bool = false) {
        guard !finished, let panel else { return }
        if isSheet, let parent, parent.attachedSheet === panel {
            parent.endSheet(panel)
            if !immediately {
                return
            }
        }
        panel.orderOut(nil)
        panel.close()
        completeDismissal()
    }

    private func completeDismissal() {
        guard !finished else { return }
        finished = true
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = outsideLocalMonitor {
            NSEvent.removeMonitor(monitor)
            outsideLocalMonitor = nil
        }
        if let monitor = outsideGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            outsideGlobalMonitor = nil
        }
        if let observer = closeObserver {
            NotificationCenter.default.removeObserver(observer)
            closeObserver = nil
        }
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        if let parent {
            parent.activeSheetSession = nil
            parent.isPresentingModalPanel = false
        }
        onFinished()
    }
}

@MainActor
final class FavoriteTextModel: ObservableObject {
    @Published var text: String {
        didSet { if text != oldValue { failure = nil } }
    }
    @Published var remark: String {
        didSet { if remark != oldValue { failure = nil } }
    }
    @Published var tagField: String {
        didSet { if tagField != oldValue { failure = nil } }
    }
    @Published private(set) var failure: String?

    let isEditing: Bool
    let title: String
    let subtitle: String
    let iconName: String
    let knownTags: [String]

    private let initialDraft: FavoriteTextDraft
    private let save: (FavoriteTextDraft) -> String?
    private var dismissAction: (() -> Void)?
    private var finished = false

    init(
        isEditing: Bool,
        title: String,
        subtitle: String,
        iconName: String,
        draft: FavoriteTextDraft,
        knownTags: [String],
        save: @escaping (FavoriteTextDraft) -> String?
    ) {
        self.isEditing = isEditing
        self.title = title
        self.subtitle = subtitle
        self.iconName = iconName
        self.initialDraft = draft
        self.text = draft.text
        self.remark = draft.remark
        self.tagField = draft.tags.joined(separator: "，")
        self.knownTags = knownTags
        self.save = save
    }

    func attachDismiss(_ action: @escaping () -> Void) {
        dismissAction = action
    }

    var selectedTags: [String] { FavoriteTextDraft.parseTags(tagField) }

    var textScalarCount: Int { text.unicodeScalars.count }

    var remarkScalarCount: Int {
        remark.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count
    }

    var validationError: String? {
        if let remarkError = FavoriteTextDraft.validateRemark(remark) {
            return remarkError
        }
        if let tagError = FavoriteTextDraft.validateTags(selectedTags) {
            return tagError
        }
        return nil
    }

    var displayedError: String? {
        validationError ?? failure
    }

    var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && validationError == nil
    }

    var hasUnsavedChanges: Bool {
        text != initialDraft.text
            || remark.trimmingCharacters(in: .whitespacesAndNewlines) != initialDraft.remark.trimmingCharacters(in: .whitespacesAndNewlines)
            || Set(selectedTags) != Set(initialDraft.tags)
    }

    func toggleTag(_ tag: String) {
        let selected = selectedTags
        tagField = (selected.contains(tag) ? selected.filter { $0 != tag } : selected + [tag]).joined(separator: "，")
    }

    func submit() {
        guard !finished, canSave else { return }
        if let message = save(FavoriteTextDraft(text: text, remark: remark, tags: selectedTags)) {
            failure = message
            return
        }
        finished = true
        dismissAction?()
    }

    func cancel() {
        dismissAction?()
    }
}

@MainActor
struct FavoriteTextEditor: View {
    @ObservedObject var model: FavoriteTextModel
    @Environment(\.appTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            subtitleView
            editorCard
            if let error = model.displayedError {
                errorRow(error)
            }
            footer
        }
        .padding(20)
        .frame(width: 460, height: 410)
        .background(theme.cardBackground)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: model.iconName)
                .font(.system(size: 18))
                .foregroundColor(Color.accentColor)

            Text(model.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(theme.primaryText)

            Spacer()

            if model.textScalarCount > 0 {
                Text("\(model.textScalarCount) 字")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundColor(theme.secondaryText)
            }
        }
    }

    private var subtitleView: some View {
        Text(model.subtitle)
            .font(.system(size: 11.5))
            .foregroundColor(theme.secondaryText)
            .lineSpacing(2)
    }

    private var editorCard: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                PlainTextEditor(text: $model.text)
                    .accessibilityLabel("正文")
                if model.text.isEmpty {
                    Text("输入常用回复、模板或任意文本…")
                        .font(.system(size: 13))
                        .foregroundColor(theme.tertiaryText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 140, maxHeight: .infinity)

            cardDivider

            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 12))
                    .foregroundColor(theme.secondaryText)
                    .frame(width: 16)
                Text("备注")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.secondaryText)
                    .frame(width: 32, alignment: .leading)
                TextField("可选，便于快速搜索", text: $model.remark)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundColor(theme.primaryText)
                if model.remarkScalarCount > 160 {
                    Text("\(model.remarkScalarCount)/\(ClipboardBackend.maxCustomLabelScalars)")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundColor(
                            model.remarkScalarCount > ClipboardBackend.maxCustomLabelScalars
                                ? Color(nsColor: .systemRed)
                                : theme.tertiaryText
                        )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            cardDivider

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "tag")
                        .font(.system(size: 12))
                        .foregroundColor(theme.secondaryText)
                        .frame(width: 16)
                    Text("标签")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(theme.secondaryText)
                        .frame(width: 32, alignment: .leading)
                    TextField("可选，多个标签用逗号分隔", text: $model.tagField)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .foregroundColor(theme.primaryText)
                }

                if !model.knownTags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.knownTags, id: \.self) { tag in
                                TagChip(title: tag, isSelected: model.selectedTags.contains(tag)) {
                                    model.toggleTag(tag)
                                }
                            }
                        }
                    }
                    .padding(.leading, 24)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(theme.cardBackground.opacity(0.35))
        }
        .background(theme.cardRowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(theme.cardBorder, lineWidth: 1)
        )
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(theme.divider)
            .frame(height: 1)
    }

    private func errorRow(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundColor(Color(nsColor: .systemRed))
            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(Color(nsColor: .systemRed))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack {
            Text("⌘⏎ 保存 · Esc 取消")
                .font(.system(size: 11))
                .foregroundColor(theme.tertiaryText)

            Spacer()

            HStack(spacing: 8) {
                Button("取消") { model.cancel() }
                    .controlSize(.regular)
                Button("保存") { model.submit() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(!model.canSave)
            }
        }
    }
}

@MainActor
final class QuickTagModel: ObservableObject {
    @Published var tagField = "" {
        didSet { if tagField != oldValue { failure = nil } }
    }
    @Published private(set) var failure: String?

    let existingTags: [String]
    let suggestedTags: [String]
    private let save: ([String]) -> String?
    private var dismissAction: (() -> Void)?
    private var finished = false

    init(existingTags: [String], suggestedTags: [String], save: @escaping ([String]) -> String?) {
        self.existingTags = existingTags
        self.suggestedTags = suggestedTags
        self.save = save
    }

    func attachDismiss(_ action: @escaping () -> Void) {
        dismissAction = action
    }

    var parsedTags: [String] { FavoriteTextDraft.parseTags(tagField) }

    var validationError: String? { FavoriteTextDraft.validateTags(parsedTags) }

    var displayedError: String? { validationError ?? failure }

    var canSubmit: Bool { !parsedTags.isEmpty && validationError == nil }

    var hasUnsavedChanges: Bool { !tagField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func toggleSuggested(_ tag: String) {
        let selected = parsedTags
        tagField = (selected.contains(tag) ? selected.filter { $0 != tag } : selected + [tag]).joined(separator: "，")
    }

    func submit() {
        guard !finished, canSubmit else { return }
        if let message = save(parsedTags) {
            failure = message
            return
        }
        finished = true
        dismissAction?()
    }

    func cancel() {
        dismissAction?()
    }
}

@MainActor
struct QuickTagSheet: View {
    @ObservedObject var model: QuickTagModel
    @Environment(\.appTheme) private var theme
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 16))
                    .foregroundColor(Color.accentColor)
                Text("添加标签")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(theme.primaryText)
                Spacer()
            }

            Text("单个标签最多 \(FavoriteTextDraft.maxTagScalars) 字，多个标签用逗号分隔；未收藏条目会自动加入收藏。")
                .font(.system(size: 11.5))
                .foregroundColor(theme.secondaryText)
                .lineSpacing(2)

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "tag")
                        .font(.system(size: 12))
                        .foregroundColor(theme.secondaryText)
                        .frame(width: 16)
                    TextField("输入标签名称", text: $model.tagField)
                        .textFieldStyle(.plain)
                        .focused($isFieldFocused)
                        .font(.system(size: 13))
                        .foregroundColor(theme.primaryText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                if !model.suggestedTags.isEmpty {
                    Rectangle()
                        .fill(theme.divider)
                        .frame(height: 1)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.suggestedTags, id: \.self) { tag in
                                TagChip(title: tag, isSelected: model.parsedTags.contains(tag)) {
                                    model.toggleSuggested(tag)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(theme.cardBackground.opacity(0.35))
                }
            }
            .background(theme.cardRowBackground)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(theme.cardBorder, lineWidth: 1)
            )

            if let error = model.displayedError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(nsColor: .systemRed))
                    Text(error)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: .systemRed))
                }
            }

            Spacer(minLength: 0)

            HStack {
                Text("⏎ 添加 · Esc 取消")
                    .font(.system(size: 11))
                    .foregroundColor(theme.tertiaryText)

                Spacer()

                HStack(spacing: 8) {
                    Button("取消") { model.cancel() }
                        .controlSize(.regular)
                    Button("添加") { model.submit() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(!model.canSubmit)
                }
            }
        }
        .padding(20)
        .frame(width: 400, height: model.suggestedTags.isEmpty ? 200 : 244)
        .background(theme.cardBackground)
        .onAppear {
            DispatchQueue.main.async {
                isFieldFocused = true
            }
        }
    }
}

enum TagColor {
    struct Swatch {
        let tint: (Double, Double, Double)
        let lightText: (Double, Double, Double)
        let darkText: (Double, Double, Double)

        var tintColor: Color { Color(red: tint.0, green: tint.1, blue: tint.2) }
        var nsTintColor: NSColor { NSColor(srgbRed: tint.0, green: tint.1, blue: tint.2, alpha: 1) }
        var lightTextColor: Color { Color(red: lightText.0, green: lightText.1, blue: lightText.2) }
        var darkTextColor: Color { Color(red: darkText.0, green: darkText.1, blue: darkText.2) }
    }

    private static let palette: [Swatch] = [
        Swatch(tint: (0.04, 0.52, 1.00), lightText: (0.00, 0.38, 0.84), darkText: (0.46, 0.74, 1.00)),
        Swatch(tint: (0.06, 0.66, 0.64), lightText: (0.02, 0.46, 0.45), darkText: (0.38, 0.86, 0.84)),
        Swatch(tint: (0.16, 0.70, 0.36), lightText: (0.09, 0.48, 0.22), darkText: (0.42, 0.88, 0.56)),
        Swatch(tint: (0.95, 0.52, 0.08), lightText: (0.72, 0.35, 0.00), darkText: (1.00, 0.72, 0.36)),
        Swatch(tint: (0.93, 0.24, 0.48), lightText: (0.74, 0.12, 0.34), darkText: (1.00, 0.54, 0.70)),
        Swatch(tint: (0.62, 0.32, 0.90), lightText: (0.45, 0.18, 0.72), darkText: (0.80, 0.60, 1.00)),
        Swatch(tint: (0.36, 0.36, 0.90), lightText: (0.24, 0.24, 0.72), darkText: (0.64, 0.64, 1.00)),
        Swatch(tint: (0.90, 0.26, 0.24), lightText: (0.72, 0.14, 0.14), darkText: (1.00, 0.54, 0.52))
    ]

    static func swatch(for tag: String) -> Swatch {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in tag.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return palette[Int(hash % UInt64(palette.count))]
    }

    static func foreground(for tag: String, colorScheme: ColorScheme) -> Color {
        let s = swatch(for: tag)
        return colorScheme == .dark ? s.darkTextColor : s.lightTextColor
    }

    static func background(for tag: String, colorScheme: ColorScheme) -> Color {
        swatch(for: tag).tintColor.opacity(colorScheme == .dark ? 0.20 : 0.13)
    }

    static func border(for tag: String, colorScheme: ColorScheme) -> Color {
        swatch(for: tag).tintColor.opacity(colorScheme == .dark ? 0.30 : 0.18)
    }

    static func solidBackground(for tag: String) -> Color {
        swatch(for: tag).tintColor
    }

    static func menuIcon(for tag: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [swatch(for: tag).nsTintColor]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    static func truncatedName(_ tag: String, maxLength: Int? = nil) -> String {
        if let maxLength, tag.count > maxLength {
            return "\(tag.prefix(maxLength - 1))…"
        }
        return tag
    }

    static func displayTitle(_ tag: String, maxLength: Int? = nil) -> String {
        "#\(truncatedName(tag, maxLength: maxLength))"
    }
}

struct TagChip: View {
    let title: String
    let isSelected: Bool
    var isTag = true
    let action: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let display = isTag ? TagColor.displayTitle(title) : title
        let fg: Color = if isSelected {
            .white
        } else if isTag {
            TagColor.foreground(for: title, colorScheme: colorScheme)
        } else {
            theme.popupSecondaryText
        }
        let bg: Color = if isSelected {
            isTag ? TagColor.solidBackground(for: title) : Color(nsColor: .controlAccentColor)
        } else if isTag {
            TagColor.background(for: title, colorScheme: colorScheme)
        } else {
            theme.popupTagBackground
        }
        let stroke: Color = (!isSelected && isTag)
            ? TagColor.border(for: title, colorScheme: colorScheme)
            : .clear

        Button(action: action) {
            Group {
                if isTag {
                    (Text("#").foregroundColor(fg.opacity(isSelected ? 0.72 : 0.62))
                     + Text(title).foregroundColor(fg))
                } else {
                    Text(title).foregroundColor(fg)
                }
            }
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(bg))
            .overlay(Capsule().strokeBorder(stroke, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(AppleTactileButtonStyle(scale: 0.94))
        .focusable(false)
        .accessibilityLabel(display)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        guard let textView = scrollView.documentView as? NSTextView else {
            errorLog("PlainTextEditor: scrollable text view has no text view")
            return scrollView
        }
        textView.isRichText = false
        textView.drawsBackground = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.string = text
        textView.delegate = context.coordinator
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}
