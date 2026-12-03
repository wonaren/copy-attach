import AppKit
import AVKit
import SwiftUI

private struct PlayerRepresentable: NSViewRepresentable {
    let url: URL
    let onReady: @Sendable () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var observation: NSKeyValueObservation?
    }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        let player = AVPlayer(url: url)
        player.isMuted = true
        view.player = player
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFrameSteppingButtons = false
        view.showsSharingServiceButton = false
        view.showsFullScreenToggleButton = true
        if let item = player.currentItem {
            let onReady = onReady
            context.coordinator.observation = item.observe(\.status, options: [.new]) { item, _ in
                if item.status == .readyToPlay {
                    DispatchQueue.main.async {
                        onReady()
                        player.play()
                    }
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context _: Context) {
        if let asset = nsView.player?.currentItem?.asset as? AVURLAsset, asset.url != url {
            nsView.player?.pause()
            nsView.player = AVPlayer(url: url)
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator _: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

private struct UpdateVideoPlayer: View {
    let url: URL
    let posterURL: URL?

    @State private var ready = false
    @State private var poster: NSImage?

    var body: some View {
        ZStack {
            PlayerRepresentable(url: url) {
                Task { @MainActor in
                    withAnimation(ReduceMotion.duration(0.2) > 0 ? .easeOut(duration: 0.2) : nil) {
                        ready = true
                    }
                }
            }
            if !ready, let poster {
                Image(nsImage: poster)
                    .resizable()
                    .scaledToFill()
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        .task {
            guard let posterURL else { return }
            if let (data, _) = try? await URLSession.shared.data(from: posterURL) {
                poster = NSImage(data: data)
            }
        }
    }
}

struct UpdateNotes {
    struct Item {
        var title: String?
        var body: String
        var linkText: String?
        var linkURL: String?
    }
    struct Video {
        var url: String
        var width: CGFloat
        var height: CGFloat
        var posterURL: String?
    }
    struct Section {
        var title: String
        var items: [Item] = []
        var paragraphs: [String] = []
        var videos: [Video] = []

        var isLinkOnly: Bool {
            !items.isEmpty && paragraphs.isEmpty && videos.isEmpty && items.allSatisfy { $0.linkURL != nil && $0.title == nil }
        }
    }
    var sections: [Section] = []
    var date: String?
    var plain: String?
}

enum UpdateNotesParser {
    static func parse(_ raw: String) -> UpdateNotes {
        if raw.contains("<") { return parseHTML(raw) }
        return parsePlainText(raw)
    }

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        let table: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&#39;", "'"), ("&apos;", "'"), ("&nbsp;", " "),
        ]
        for (k, v) in table { out = out.replacingOccurrences(of: k, with: v) }
        if let re = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let ns = out as NSString
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                if let cp = UInt32(ns.substring(with: m.range(at: 1))), let scalar = Unicode.Scalar(cp) {
                    out = (out as NSString).replacingCharacters(in: m.range, with: String(scalar))
                }
            }
        }
        return out
    }

    private static func inlineHTMLToMarkdown(_ s: String) -> String {
        var out = s
        func substitute(_ pattern: String, _ template: String) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return }
            let ns = out as NSString
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                var rep = template
                for g in stride(from: re.numberOfCaptureGroups, through: 1, by: -1) {
                    rep = rep.replacingOccurrences(of: "$\(g)", with: ns.substring(with: m.range(at: g)))
                }
                out = (out as NSString).replacingCharacters(in: m.range, with: rep)
            }
        }
        substitute("<a\\s[^>]*href=\"([^\"]*)\"[^>]*>(.*?)</a>", "[$2]($1)")
        substitute("<strong>(.*?)</strong>", "**$1**")
        substitute("<b>(.*?)</b>", "**$1**")
        substitute("<em>(.*?)</em>", "*$1*")
        substitute("<code>(.*?)</code>", "`$1`")
        if let re = try? NSRegularExpression(pattern: "</?[a-zA-Z][^>]*>") {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        out = decodeEntities(out)
        out = out.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespaces)
    }

    private static func splitItem(_ markdown: String) -> UpdateNotes.Item {
        var linkText: String?
        var linkURL: String?
        let body = markdown
        if let re = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\(([^)]+)\\)"),
           let m = re.firstMatch(in: markdown, range: NSRange(markdown.startIndex..., in: markdown)) {
            let ns = markdown as NSString
            linkText = ns.substring(with: m.range(at: 1))
            linkURL = ns.substring(with: m.range(at: 2))
        }
        if body.hasPrefix("**"), let closeRange = body.range(of: "**", range: body.index(body.startIndex, offsetBy: 2)..<body.endIndex) {
            let title = String(body[body.index(body.startIndex, offsetBy: 2)..<closeRange.lowerBound])
            var rest = String(body[closeRange.upperBound...])
            rest = rest.trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("：") || rest.hasPrefix(":") {
                rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            return UpdateNotes.Item(title: title, body: rest, linkText: linkText, linkURL: linkURL)
        }
        if let idx = body.firstIndex(of: "：") ?? body.firstIndex(of: ":") {
            let title = String(body[body.startIndex..<idx]).trimmingCharacters(in: .whitespaces)
            let rest = String(body[body.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty && title.count <= 30 && !rest.isEmpty && linkText == nil {
                return UpdateNotes.Item(title: title, body: rest, linkText: linkText, linkURL: linkURL)
            }
        }
        return UpdateNotes.Item(title: nil, body: body, linkText: linkText, linkURL: linkURL)
    }

    private static func isVideoFileURL(_ s: String) -> Bool {
        let lower = s.lowercased()
        if lower.contains("user-attachments/assets/") { return true }
        if lower.contains("private-user-images.githubusercontent.com") && lower.contains(".mp4") { return true }
        if lower.contains("github-production-user-asset") && lower.contains(".mp4") { return true }
        for ext in [".mp4", ".mov", ".m4v", ".webm"] {
            if lower.contains(ext) {
                let path = lower.components(separatedBy: "?")[0].components(separatedBy: "#")[0]
                if path.hasSuffix(ext) { return true }
            }
        }
        return false
    }

    static func canonicalVideoURL(_ url: String) -> String {
        for host in ["private-user-images.githubusercontent.com", "github-production-user-asset"] {
            if url.lowercased().contains(host),
               let re = try? NSRegularExpression(pattern: "/[0-9]+/[0-9]+-([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\\."),
               let m = re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) {
                let uuid = (url as NSString).substring(with: m.range(at: 1))
                return "https://github.com/user-attachments/assets/\(uuid)"
            }
        }
        return url
    }

    static func makeVideo(fromRawURL raw: String, filenameHint: String? = nil) -> UpdateNotes.Video? {
        guard isVideoFileURL(raw) else { return nil }
        let canonical = canonicalVideoURL(raw)
        let dims = videoDimensions(fromURL: raw)
            ?? filenameHint.flatMap { videoDimensions(fromURL: $0) }
            ?? (CGFloat(16), CGFloat(9))
        var poster: String?
        if videoDimensions(fromURL: raw) != nil {
            poster = posterURL(forVideoURL: raw.components(separatedBy: "?")[0])
        }
        return UpdateNotes.Video(url: canonical, width: dims.0, height: dims.1, posterURL: poster)
    }

    static func videoLink(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let re = try? NSRegularExpression(pattern: "^\\[[^\\]]*\\]\\(([^)]+)\\)$"),
           let m = re.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)) {
            let url = (trimmed as NSString).substring(with: m.range(at: 1))
            if isVideoFileURL(url) { return url }
        }
        if isVideoFileURL(trimmed), !trimmed.contains(" ") { return trimmed }
        return nil
    }

    static func posterURL(forVideoURL url: String) -> String {
        let exts = [".mp4", ".mov", ".m4v", ".webm"]
        for ext in exts {
            if let range = url.lowercased().range(of: ext + "$", options: .regularExpression) {
                var out = url
                out.replaceSubrange(range, with: "-poster.jpg")
                return out
            }
        }
        return url + "-poster.jpg"
    }

    static func videoAttribute(_ tag: String, name: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\(name)=\"([^\"]*)\"")
        else { return nil }
        guard let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        return decodeEntities((tag as NSString).substring(with: m.range(at: 1)))
    }

    static func videoDimensions(fromURL url: String) -> (CGFloat, CGFloat)? {
        let name = (url as NSString).lastPathComponent
        guard let re = try? NSRegularExpression(pattern: "-(\\d+)x(\\d+)\\."),
           let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
        let ns = name as NSString
        guard let w = Double(ns.substring(with: m.range(at: 1))),
              let h = Double(ns.substring(with: m.range(at: 2))), w > 0, h > 0 else { return nil }
        return (CGFloat(w), CGFloat(h))
    }

    static func parseHTML(_ html: String) -> UpdateNotes {
        var notes = UpdateNotes()
        if let re = try? NSRegularExpression(pattern: "<h2[^>]*>(.*?)</h2>", options: [.dotMatchesLineSeparators]),
           let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)) {
            let h2 = decodeEntities((html as NSString).substring(with: m.range(at: 1)))
            if let dre = try? NSRegularExpression(pattern: "(\\d{4})-(\\d{2})-(\\d{2})"),
               let dm = dre.firstMatch(in: h2, range: NSRange(h2.startIndex..., in: h2)) {
                let ns = h2 as NSString
                let y = ns.substring(with: dm.range(at: 1))
                let mo = ns.substring(with: dm.range(at: 2))
                let d = ns.substring(with: dm.range(at: 3))
                notes.date = "\(y) 年 \(Int(mo) ?? 0) 月 \(Int(d) ?? 0) 日"
            }
        }
        var filenameHints: [String] = []
        if let fre = try? NSRegularExpression(pattern: "class=\"m-1\"[^>]*>([^<]+\\.(?:mp4|mov|m4v|webm))", options: [.caseInsensitive]) {
            let hns = html as NSString
            for fm in fre.matches(in: html, range: NSRange(location: 0, length: hns.length)) {
                filenameHints.append(hns.substring(with: fm.range(at: 1)))
            }
        }
        guard let re = try? NSRegularExpression(
            pattern: "<h3[^>]*>(.*?)</h3>|<li[^>]*>(.*?)</li>|<p[^>]*>(.*?)</p>|(<video\\s[^>]*>)",
            options: [.dotMatchesLineSeparators]
        ) else {
            notes.plain = html
            return notes
        }
        let ns = html as NSString
        var videoIndex = 0
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            if m.range(at: 4).location != NSNotFound {
                let tag = ns.substring(with: m.range(at: 4))
                let hint = videoIndex < filenameHints.count ? filenameHints[videoIndex] : nil
                videoIndex += 1
                guard let src = videoAttribute(tag, name: "src"), !src.isEmpty,
                      let video = makeVideo(fromRawURL: src, filenameHint: hint) else { continue }
                if notes.sections.isEmpty { notes.sections.append(UpdateNotes.Section(title: "")) }
                notes.sections[notes.sections.count - 1].videos.append(video)
                continue
            }
            if m.range(at: 1).location != NSNotFound {
                let title = inlineHTMLToMarkdown(ns.substring(with: m.range(at: 1)))
                guard !title.isEmpty else { continue }
                notes.sections.append(UpdateNotes.Section(title: title))
            } else if m.range(at: 2).location != NSNotFound {
                let md = inlineHTMLToMarkdown(ns.substring(with: m.range(at: 2)))
                guard !md.isEmpty else { continue }
                if notes.sections.isEmpty { notes.sections.append(UpdateNotes.Section(title: "")) }
                if let videoURL = videoLink(from: md), let video = makeVideo(fromRawURL: videoURL) {
                    notes.sections[notes.sections.count - 1].videos.append(video)
                } else {
                    notes.sections[notes.sections.count - 1].items.append(splitItem(md))
                }
            } else if m.range(at: 3).location != NSNotFound {
                let md = inlineHTMLToMarkdown(ns.substring(with: m.range(at: 3)))
                guard !md.isEmpty else { continue }
                if notes.sections.isEmpty { notes.sections.append(UpdateNotes.Section(title: "")) }
                if let videoURL = videoLink(from: md), let video = makeVideo(fromRawURL: videoURL) {
                    notes.sections[notes.sections.count - 1].videos.append(video)
                } else {
                    notes.sections[notes.sections.count - 1].paragraphs.append(md)
                }
            }
        }
        if notes.sections.isEmpty { notes.plain = html }
        return notes
    }

    static func parsePlainText(_ text: String) -> UpdateNotes {
        var notes = UpdateNotes()
        struct L {
            var text: String
            var isBullet: Bool
        }
        var ls: [L] = []
        var isFirst = true
        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if isFirst {
                isFirst = false
                if line.hasPrefix("["), let re = try? NSRegularExpression(pattern: "(\\d{4})-(\\d{2})-(\\d{2})"),
                   let dm = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let ns = line as NSString
                    let y = ns.substring(with: dm.range(at: 1))
                    let mo = ns.substring(with: dm.range(at: 2))
                    let d = ns.substring(with: dm.range(at: 3))
                    notes.date = "\(y) 年 \(Int(mo) ?? 0) 月 \(Int(d) ?? 0) 日"
                    continue
                }
            }
            var t = line
            var isBullet = false
            if t.hasPrefix("•") || t.hasPrefix("-") || t.hasPrefix("*") {
                isBullet = true
                t = String(t.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            ls.append(L(text: t, isBullet: isBullet))
        }
        for (i, l) in ls.enumerated() {
            if l.isBullet {
                if notes.sections.isEmpty { notes.sections.append(.init(title: "")) }
                notes.sections[notes.sections.count - 1].items.append(splitItem(l.text))
            } else {
                let nextIsBullet = i + 1 < ls.count && ls[i + 1].isBullet
                if nextIsBullet && l.text.count <= 30 {
                    notes.sections.append(.init(title: l.text))
                } else {
                    if notes.sections.isEmpty { notes.sections.append(.init(title: "")) }
                    notes.sections[notes.sections.count - 1].paragraphs.append(l.text)
                }
            }
        }
        if notes.sections.isEmpty { notes.plain = text }
        return notes
    }
}

@MainActor
final class UpdateCompleteWindow: NSPanel {
    static let shared = UpdateCompleteWindow()

    private var hostingView: NSHostingView<AnyView>?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    private init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 200),
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        isMovableByWindowBackground = false
        isOpaque = false
        backgroundColor = NSColor(white: 0, alpha: 0.001)
        level = .floating
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hasShadow = true
        animationBehavior = .none
    }

    private func makeContent(version: String, notes: String?, width: CGFloat?, scrollable: Bool) -> AnyView {
        AnyView(
            UpdateCompleteView(version: version, notes: notes, width: width, scrollable: scrollable) { [weak self] in
                self?.dismiss()
            }
            .withAppTheme()
        )
    }

    private var containerView: NSView?

    func show(version: String, notes: String?) {
        let host: NSHostingView<AnyView>
        if let hostingView, containerView != nil {
            host = hostingView
        } else {
            let newHost = NSHostingView(rootView: makeContent(version: version, notes: notes, width: nil, scrollable: false))
            newHost.safeAreaRegions = []
            let clip = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 200))
            let material = NSVisualEffectView(frame: clip.bounds)
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.autoresizingMask = [.width, .height]
            clip.addSubview(material)
            newHost.frame = clip.bounds
            newHost.autoresizingMask = [.width, .height]
            clip.addSubview(newHost)
            contentView = clip
            containerView = clip
            hostingView = newHost
            host = newHost
        }

        host.rootView = makeContent(version: version, notes: notes, width: nil, scrollable: false)
        host.layoutSubtreeIfNeeded()
        let natural = host.fittingSize
        let width = min(max(natural.width, 380), 560)

        host.rootView = makeContent(version: version, notes: notes, width: width, scrollable: false)
        setContentSize(NSSize(width: width, height: 200))
        host.layoutSubtreeIfNeeded()
        var height = host.fittingSize.height

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let cap = (screen?.visibleFrame.height ?? 900) - 100
        if height > cap {
            height = cap
            host.rootView = makeContent(version: version, notes: notes, width: width, scrollable: true)
        }

        let size = NSSize(width: width, height: max(height, 140))
        setContentSize(size)
        centerOnScreen(size: size)

        let fadeIn = ReduceMotion.duration(0.2)
        alphaValue = fadeIn > 0 ? 0 : 1
        orderFrontRegardless()
        makeKey()
        guard fadeIn > 0 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = fadeIn
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeIn + 0.1) { [weak self] in
            guard let self, self.alphaValue < 0.5 else { return }
            debugLog("[update] fade-in dropped; snapping window visible")
            self.alphaValue = 1
        }
    }

    func dismiss() {
        let fadeOut = ReduceMotion.duration(0.15)
        guard fadeOut > 0 else {
            alphaValue = 0
            orderOut(nil)
            contentView = nil
            hostingView = nil
            containerView = nil
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = fadeOut
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.orderOut(nil)
                self?.contentView = nil
                self?.hostingView = nil
                self?.containerView = nil
            }
        })
    }

    private func centerOnScreen(size: NSSize) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: frame.midX - size.width / 2,
                               y: frame.midY - size.height / 2))
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 || event.keyCode == 36 {
            dismiss()
            return
        }
        super.keyDown(with: event)
    }
}

private struct UpdateCompleteView: View {
    let version: String
    let notes: String?
    var width: CGFloat? = nil
    var scrollable: Bool = false
    let onClose: () -> Void

    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(HistoryPopupContent.popupBackgroundOpacityKey) private var popupBackgroundOpacity = HistoryPopupContent.popupBackgroundOpacityDefault

    private var parsed: UpdateNotes? {
        guard let notes, !notes.isEmpty else { return nil }
        return UpdateNotesParser.parse(notes)
    }

    private var effectiveBackgroundOpacity: Double {
        if reduceTransparency || colorSchemeContrast == .increased { return 1.0 }
        return min(max(popupBackgroundOpacity, HistoryPopupContent.popupBackgroundOpacityRange.lowerBound),
                   HistoryPopupContent.popupBackgroundOpacityRange.upperBound)
    }

    private func notesContent(_ notes: UpdateNotes) -> some View {
        VStack(alignment: .leading, spacing: 26) {
            ForEach(Array(visibleSections(notes).enumerated()), id: \.offset) { _, section in
                sectionView(section)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 4)
        .padding(.bottom, 20)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let parsed, parsed.plain == nil, !visibleSections(parsed).isEmpty {
                if scrollable {
                    ScrollView {
                        notesContent(parsed)
                    }
                } else {
                    notesContent(parsed)
                }
                footerBar
            } else {
                Text(parsed?.plain ?? "更新日志暂不可用。")
                    .font(.system(size: 13))
                    .foregroundColor(theme.popupSecondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                footerBar
            }
        }
        .frame(width: width)
        .background(theme.popupBackground.opacity(effectiveBackgroundOpacity))
    }

    private func visibleSections(_ notes: UpdateNotes) -> [UpdateNotes.Section] {
        notes.sections.filter { !$0.isLinkOnly }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon = NSImage(named: NSImage.applicationIconName) {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 52, height: 52)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("已更新到 v\(version)")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(theme.popupPrimaryText)
                if let date = parsed?.date {
                    Text(date)
                        .font(.system(size: 11.5))
                        .foregroundColor(theme.popupDimText)
                }
            }
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(theme.popupMutedText)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(theme.popupRowHover))
            }
            .buttonStyle(AppleTactileButtonStyle(scale: 0.9))
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 18)
    }

    private func sectionAccent(_ title: String) -> (icon: String, color: Color)? {
        switch title {
        case "新增功能":
            return ("sparkles", colorScheme == .dark
                ? Color(nsColor: NSColor(srgbRed: 0.35, green: 0.78, blue: 0.45, alpha: 1))
                : Color(nsColor: NSColor(srgbRed: 0.10, green: 0.55, blue: 0.24, alpha: 1)))
        case "体验优化":
            return ("arrow.up.forward.circle", colorScheme == .dark
                ? Color(nsColor: NSColor(srgbRed: 0.38, green: 0.68, blue: 0.98, alpha: 1))
                : Color(nsColor: NSColor(srgbRed: 0.10, green: 0.42, blue: 0.85, alpha: 1)))
        case "问题修复":
            return ("wrench.and.screwdriver", colorScheme == .dark
                ? Color(nsColor: NSColor(srgbRed: 0.98, green: 0.65, blue: 0.30, alpha: 1))
                : Color(nsColor: NSColor(srgbRed: 0.80, green: 0.45, blue: 0.05, alpha: 1)))
        default:
            return nil
        }
    }

    private func sectionView(_ section: UpdateNotes.Section) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !section.title.isEmpty {
                HStack(spacing: 6) {
                    if let accent = sectionAccent(section.title) {
                        Image(systemName: accent.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(accent.color)
                        Text(section.title)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(accent.color)
                    } else {
                        Text(section.title)
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundColor(theme.popupPrimaryText)
                    }
                }
            }
            ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                itemView(item)
            }
            ForEach(Array(section.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(paragraph)
                    .font(.system(size: 13))
                    .foregroundColor(theme.popupSecondaryText)
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            ForEach(Array(section.videos.enumerated()), id: \.offset) { _, video in
                if let url = URL(string: video.url) {
                    UpdateVideoPlayer(url: url, posterURL: video.posterURL.flatMap { URL(string: $0) })
                        .aspectRatio(video.width / video.height, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    private func itemView(_ item: UpdateNotes.Item) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle()
                .fill(theme.popupDimText)
                .frame(width: 4, height: 4)
                .padding(.leading, 2)
                .offset(y: -1)
            VStack(alignment: .leading, spacing: 1) {
                if let title = item.title {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(theme.popupPrimaryText)
                    + Text(linkified("　" + item.body, item: item))
                        .font(.system(size: 13))
                        .foregroundColor(theme.popupSecondaryText)
                } else {
                    Text(linkified(item.body, item: item))
                        .font(.system(size: 13))
                        .foregroundColor(theme.popupSecondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .lineSpacing(3)
        }
    }

    private func linkified(_ text: String, item _: UpdateNotes.Item) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    private var footerBar: some View {
        HStack {
            Spacer()
            Button(action: onClose) {
                Text("完成")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(theme.updateActionText)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(theme.updateActionBackground)
                    )
            }
            .buttonStyle(AppleTactileButtonStyle(scale: 0.96))
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
        .padding(.top, 6)
    }
}
