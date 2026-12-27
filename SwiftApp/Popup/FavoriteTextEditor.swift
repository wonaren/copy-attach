import AppKit
import SwiftUI

struct FavoriteTextDraft {
    var text = ""
    var remark = ""
    var tags: [String] = []

    static func parseTags(_ raw: String) -> [String] {
        var seen: Set<String> = []
        return raw.components(separatedBy: CharacterSet(charactersIn: ",，\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

@MainActor
final class FavoriteTextModel: ObservableObject {
    @Published var text: String
    @Published var remark: String
    @Published var tagField: String
    @Published private(set) var failure: String?
    let knownTags: [String]
    private let save: (FavoriteTextDraft) -> String?
    private var finished = false

    init(draft: FavoriteTextDraft, knownTags: [String], save: @escaping (FavoriteTextDraft) -> String?) {
        text = draft.text
        remark = draft.remark
        tagField = draft.tags.joined(separator: "，")
        self.knownTags = knownTags
        self.save = save
    }

    var selectedTags: [String] { FavoriteTextDraft.parseTags(tagField) }

    var canSave: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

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
        NSApp.stopModal(withCode: .OK)
    }

    func cancel() {
        NSApp.stopModal(withCode: .cancel)
    }
}

final class FavoriteTextPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        NSApp.stopModal(withCode: .cancel)
    }

    @MainActor
    static func run(title: String,
                    draft: FavoriteTextDraft,
                    knownTags: [String],
                    over popup: NSWindow,
                    save: @escaping (FavoriteTextDraft) -> String?) {
        let size = NSSize(width: 440, height: 380)
        let panel = FavoriteTextPanel(
            contentRect: NSRect(x: popup.frame.midX - size.width / 2,
                                y: popup.frame.midY - size.height / 2,
                                width: size.width, height: size.height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let model = FavoriteTextModel(draft: draft, knownTags: knownTags, save: save)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: FavoriteTextEditor(model: model))
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard NSApp.modalWindow === panel else { return event }
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
            if event.keyCode == 53 {
                MainActor.assumeIsolated { model.cancel() }
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76, event.modifierFlags.contains(.command) {
                MainActor.assumeIsolated { model.submit() }
                return nil
            }
            return event
        }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.runModal(for: panel)
        if let monitor { NSEvent.removeMonitor(monitor) }
        panel.orderOut(nil)
        panel.contentView = nil
    }
}

@MainActor
struct FavoriteTextEditor: View {
    @ObservedObject var model: FavoriteTextModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PlainTextEditor(text: $model.text)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
                .accessibilityLabel("正文")
            TextField("备注（可选）", text: $model.remark)
            TextField("标签（可选，用逗号分隔）", text: $model.tagField)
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
            }
            HStack {
                if let failure = model.failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(Color(nsColor: .systemRed))
                }
                Spacer()
                Button("取消") { model.cancel() }
                Button("保存  ⌘⏎") { model.submit() }
                    .disabled(!model.canSave)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(14)
        .withAppTheme()
    }
}

struct TagChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @Environment(\.appTheme) private var theme

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSelected ? .white : theme.popupSecondaryText)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isSelected ? Color(nsColor: .controlAccentColor) : theme.popupTagBackground))
                .contentShape(Capsule())
        }
        .buttonStyle(AppleTactileButtonStyle(scale: 0.94))
        .focusable(false)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            errorLog("PlainTextEditor: scrollable text view has no text view")
            return scrollView
        }
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 13)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.string = text
        textView.delegate = context.coordinator
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {}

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
