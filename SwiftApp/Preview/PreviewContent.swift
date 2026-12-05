import AppKit
import Observation
import SwiftUI

@Observable
final class PreviewDismissState {
    var isDismissing = false
    var duration: TimeInterval = 0.15
    var scale: CGFloat = 1.04
    var blur: CGFloat = 16.0
}

@Observable
final class MiniPreviewState {
    var item: ClipboardItem

    init(item: ClipboardItem) {
        self.item = item
    }
}

struct PreviewContent: View {
    private enum ItemSource {
        case fixed(ClipboardItem)
        case mini(MiniPreviewState)

        var item: ClipboardItem {
            switch self {
            case .fixed(let item): return item
            case .mini(let state): return state.item
            }
        }
    }

    private let source: ItemSource
    var item: ClipboardItem { source.item }
    private let maxPixelOverride: Int?
    private let onTapWhenUnzoomed: (() -> Void)?
    private let onPaste: ((Int) -> Void)?
    private let onClose: (() -> Void)?
    private let onPin: (() -> Void)?
    private let onImageLoaded: ((DecodedImage) -> Void)?
    private let onFullImageLoaded: ((DecodedImage) -> Void)?
    private let showsZoomHint: Bool
    private let hoverState: PreviewHoverState?
    private let dismissState: PreviewDismissState?
    private let expandStartHeight: CGFloat?
    private let expandEndHeight: CGFloat?
    private let embedded: Bool

    @State private var decoded: DecodedImage?
    @State private var imageDbId: Int?
    @State private var hasFailed = false
    @State private var hasAppeared = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    init(item: ClipboardItem,
         initialPreview: DecodedImage? = nil,
         maxPixelOverride: Int? = nil,
         onTapWhenUnzoomed: (() -> Void)? = nil,
         onPaste: ((Int) -> Void)? = nil,
         onClose: (() -> Void)? = nil,
         onPin: (() -> Void)? = nil,
         onImageLoaded: ((DecodedImage) -> Void)? = nil,
         onFullImageLoaded: ((DecodedImage) -> Void)? = nil,
         showsZoomHint: Bool = false,
         hoverState: PreviewHoverState? = nil,
         dismissState: PreviewDismissState? = nil,
         expandStartHeight: CGFloat? = nil,
         expandEndHeight: CGFloat? = nil,
         embedded: Bool = false) {
        self.init(source: .fixed(item),
                  initialPreview: initialPreview,
                  maxPixelOverride: maxPixelOverride,
                  onTapWhenUnzoomed: onTapWhenUnzoomed,
                  onPaste: onPaste,
                  onClose: onClose,
                  onPin: onPin,
                  onImageLoaded: onImageLoaded,
                  onFullImageLoaded: onFullImageLoaded,
                  showsZoomHint: showsZoomHint,
                  hoverState: hoverState,
                  dismissState: dismissState,
                  expandStartHeight: expandStartHeight,
                  expandEndHeight: expandEndHeight,
                  embedded: embedded)
    }

    init(miniState: MiniPreviewState,
         maxPixelOverride: Int? = nil,
         onTapWhenUnzoomed: (() -> Void)? = nil,
         onImageLoaded: ((DecodedImage) -> Void)? = nil,
         showsZoomHint: Bool = false,
         hoverState: PreviewHoverState? = nil,
         dismissState: PreviewDismissState? = nil) {
        self.init(source: .mini(miniState),
                  initialPreview: nil,
                  maxPixelOverride: maxPixelOverride,
                  onTapWhenUnzoomed: onTapWhenUnzoomed,
                  onPaste: nil,
                  onClose: nil,
                  onPin: nil,
                  onImageLoaded: onImageLoaded,
                  onFullImageLoaded: nil,
                  showsZoomHint: showsZoomHint,
                  hoverState: hoverState,
                  dismissState: dismissState,
                  expandStartHeight: nil,
                  expandEndHeight: nil,
                  embedded: false)
    }

    private init(source: ItemSource,
                 initialPreview: DecodedImage?,
                 maxPixelOverride: Int?,
                 onTapWhenUnzoomed: (() -> Void)?,
                 onPaste: ((Int) -> Void)?,
                 onClose: (() -> Void)?,
                 onPin: (() -> Void)?,
                 onImageLoaded: ((DecodedImage) -> Void)?,
                 onFullImageLoaded: ((DecodedImage) -> Void)?,
                 showsZoomHint: Bool,
                 hoverState: PreviewHoverState?,
                 dismissState: PreviewDismissState?,
                 expandStartHeight: CGFloat?,
                 expandEndHeight: CGFloat?,
                 embedded: Bool) {
        self.source = source
        let item = source.item
        self.maxPixelOverride = maxPixelOverride
        self.onTapWhenUnzoomed = onTapWhenUnzoomed
        self.onPaste = onPaste
        self.onClose = onClose
        self.onPin = onPin
        self.onImageLoaded = onImageLoaded
        self.onFullImageLoaded = onFullImageLoaded
        self.showsZoomHint = showsZoomHint
        self.hoverState = hoverState
        self.dismissState = dismissState
        self.expandStartHeight = expandStartHeight
        self.expandEndHeight = expandEndHeight
        self.embedded = embedded
        let dbId: Int? = {
            if case .image(_, let dbId, _, _, _, _, _, _, _) = item { return dbId }
            return nil
        }()
        let seeded = initialPreview ?? dbId.flatMap { id in
            ClipboardBackend.shared.cachedThumbnail(dbId: id).map { DecodedImage(image: $0) }
        }
        self._decoded = State(initialValue: seeded)
        self._imageDbId = State(initialValue: seeded == nil ? nil : dbId)
    }

    private struct ImageLoadKey: Hashable {
        let dbId: Int
        let maxPixel: Int?
    }

    private var imageLoadKey: ImageLoadKey {
        ImageLoadKey(dbId: currentDbId, maxPixel: maxPixelOverride)
    }

    private var currentDbId: Int {
        guard case .image(_, let dbId, _, _, _, _, _, _, _) = item else { return 0 }
        return dbId
    }

    private var imagePixelSize: (w: Int, h: Int) {
        guard case .image(_, _, let w, let h, _, _, _, _, _) = item else { return (0, 0) }
        return (w, h)
    }

    private var previewTextNSColor: NSColor {
        if let cgColor = theme.previewPrimaryText.cgColor,
           let color = NSColor(cgColor: cgColor) {
            return color
        }
        return colorScheme == .dark
            ? NSColor(white: 0.83, alpha: 1.0)
            : NSColor(white: 0.22, alpha: 1.0)
    }

    var body: some View {
        ZStack {
            if embedded {
                theme.popupBackground
            } else if showsZoomHint || !item.isImage {
                theme.popupBackgroundSolid
            }

            switch item {
            case .text:
                textContent
            case .image:
                imageContent(dbId: currentDbId)
            }
        }
        .overlay {
            if showsZoomHint {
                miniHoverHint
            }
        }
        .scaleEffect(showsZoomHint && !hasAppeared ? ReduceMotion.scale(0.97) : 1.0)
        .scaleEffect(dismissState?.isDismissing == true ? (dismissState?.scale ?? 1.04) : 1.0, anchor: .center)
        .blur(radius: dismissState?.isDismissing == true ? (dismissState?.blur ?? 16.0) : 0.0)
        .opacity(dismissState?.isDismissing == true ? 0.0 : 1.0)
        .animation(ReduceMotion.animation(.easeOut(duration: dismissState?.duration ?? 0.15)),
                   value: dismissState?.isDismissing)
        .onAppear {
            guard showsZoomHint else { return }
            withAnimation(ReduceMotion.animation(.spring(response: 0.18, dampingFraction: 0.86))) {
                hasAppeared = true
            }
        }
    }

    private var isHoveringBubble: Bool {
        hoverState?.isHovering ?? false
    }

    @ViewBuilder
    private var textContent: some View {
        let prepared = PreviewTextLayout.prepare(item.preview)
        let isDark = colorScheme == .dark
        if showsZoomHint {
            miniTextContent(prepared)
        } else {
            VStack(spacing: 0) {
                LargeTextView(
                    preparedText: prepared,
                    textColor: previewTextNSColor,
                    isDark: isDark,
                    onTap: onTapWhenUnzoomed
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.previewBackground)

                Divider()
                    .opacity(isDark ? 0.12 : 0.08)

                PreviewFooterBar(
                    item: item,
                    details: .text(prepared),
                    onPaste: onPaste,
                    onClose: onClose
                )
            }
        }
    }

    private func miniTextContent(_ prepared: PreparedPreviewText) -> some View {
        Text(prepared.displayText)
            .font(miniTextFont(prepared.kind))
            .foregroundColor(theme.previewPrimaryText)
            .lineLimit(6)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(9)
            .background(
                Rectangle()
                    .fill(theme.previewBackground)
            )
            .contentShape(Rectangle())
            .onTapGesture { onTapWhenUnzoomed?() }
    }

    private func miniTextFont(_ kind: TextContentKind) -> Font {
        kind == .prose ? .system(size: 12) : .system(size: 12, design: .monospaced)
    }

    @ViewBuilder
    private func imageContent(dbId: Int) -> some View {
        Group {
            if showsZoomHint {
                miniImageContent
            } else if let startH = expandStartHeight, let endH = expandEndHeight, endH > startH {
                GeometryReader { geo in
                    largeImageStack(dbId: dbId,
                                    t: min(max((geo.size.height - startH) / (endH - startH), 0), 1))
                }
            } else {
                largeImageStack(dbId: dbId, t: 1)
            }
        }
        .task(id: imageLoadKey, priority: .userInitiated) {
            await loadImage(dbId: dbId)
        }
        .onDisappear {
            decoded = nil
            imageDbId = nil
            hasFailed = false
        }
    }

    private func largeImageStack(dbId: Int, t: CGFloat) -> some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let size = geo.size
                let aspect = CGFloat(max(1, imagePixelSize.w)) / CGFloat(max(1, imagePixelSize.h))
                let width = min(size.width, ceil(size.height * aspect))
                largeImageBody(dbId: dbId)
                    .frame(width: width, height: min(size.height, ceil(width / aspect)))
                    .background(theme.previewBackground)
                    .clipShape(PreviewBottomRoundedClip())
                    .background(theme.popupBackgroundSolid)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
                .opacity((colorScheme == .dark ? 0.12 : 0.08) * t)
                .frame(height: t)
                .background(theme.popupBackgroundSolid)

            PreviewFooterBar(
                item: item,
                details: .image(width: imagePixelSize.w, height: imagePixelSize.h),
                onPaste: onPaste,
                onClose: onClose,
                onPin: onPin,
                collapsing: t < 1
            )
            .frame(height: PreviewFooterBar.height * t)
            .background(theme.popupBackgroundSolid)
            .opacity(t)
        }
    }

    @ViewBuilder
    private var miniImageContent: some View {
        if let decoded {
            if let surface = decoded.surface {
                SurfaceImageView(surface: surface,
                                 cornerRadius: 0,
                                 onTap: onTapWhenUnzoomed)
            } else if let img = decoded.image {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { onTapWhenUnzoomed?() }
            }
        } else if hasFailed {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 24))
                .foregroundColor(theme.previewSecondaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            imageLoadingPlaceholder
        }
    }

    private func largeImageBody(dbId: Int) -> some View {
        Group {
            if let decoded {
                ZoomableImageView(decoded: decoded, dbId: dbId, onTapWhenUnzoomed: onTapWhenUnzoomed)
            } else if hasFailed {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 24))
                    .foregroundColor(theme.previewSecondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                imageLoadingPlaceholder
            }
        }
    }

    private var imageLoadingPlaceholder: some View {
        ZStack {
            Rectangle()
                .fill(theme.previewBackground)
            VStack(spacing: 12) {
                Image(systemName: "photo")
                    .font(.system(size: 32))
                    .foregroundColor(theme.previewSecondaryText)
                    .reduceMotionSymbol(.pulse)
                Text("载入预览中…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(theme.previewSecondaryText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
        .linearShimmer(isActive: true, duration: 1.3)
        .contentShape(Rectangle())
        .onTapGesture { onTapWhenUnzoomed?() }
    }

    private var miniHoverHint: some View {
        ZStack {
            cornerMark
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(8)
            cornerMark
                .rotationEffect(.degrees(180))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(8)
        }
        .opacity(isHoveringBubble ? 1 : 0)
        .scaleEffect(isHoveringBubble ? 1 : ReduceMotion.scale(0.94))
        .animation(ReduceMotion.animation(.easeOut(duration: 0.12)), value: isHoveringBubble)
        .allowsHitTesting(false)
    }

    private var cornerMark: some View {
        ZStack {
            CornerMarkShape()
                .stroke(Color.black.opacity(0.55),
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            CornerMarkShape()
                .stroke(Color.white,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 20, height: 20)
    }

    private func applyImage(_ newImage: DecodedImage) {
        decoded = newImage
        imageDbId = currentDbId
        onImageLoaded?(newImage)
        onFullImageLoaded?(newImage)
    }

    private func loadImage(dbId: Int) async {
        guard dbId != 0 else { return }
        let perfLoad = PerfSpan.start("swift", "preview.image_load")
        perfLoad?.val = Int64(dbId)
        perfLoad?.data = "cancelled"
        defer { perfLoad?.end() }

        if imageDbId != dbId {
            decoded = ClipboardBackend.shared.cachedThumbnail(dbId: dbId).map { DecodedImage(image: $0) }
            imageDbId = dbId
            hasFailed = false
        }

        if let decoded {
            onImageLoaded?(decoded)
        }

        let screenSize = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let size = imagePixelSize
        let maxPixel = maxPixelOverride
            ?? ImageDecode.previewBudget(width: size.w, height: size.h,
                                         screenSize: screenSize, scale: scale)
        let loaded = await ImageDecode.previewImageAsync(dbId: dbId,
                                                         sourceWidth: size.w,
                                                         sourceHeight: size.h,
                                                         maxPixel: maxPixel)

        guard currentDbId == dbId, !Task.isCancelled else { return }

        if let loaded {
            applyImage(loaded)
            hasFailed = false
            perfLoad?.data = showsZoomHint ? "mini" : "large"
        } else if decoded == nil {
            hasFailed = true
            perfLoad?.data = "unavailable"
        }
    }
}

private struct CornerMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let inset: CGFloat = 1
        let minX = rect.minX + inset
        let minY = rect.minY + inset
        let maxX = rect.maxX - inset
        let maxY = rect.maxY - inset
        let radius = min(6, (maxX - minX) / 2, (maxY - minY) / 2)

        var path = Path()
        path.move(to: CGPoint(x: maxX, y: minY))
        path.addLine(to: CGPoint(x: minX + radius, y: minY))
        path.addQuadCurve(to: CGPoint(x: minX, y: minY + radius),
                          control: CGPoint(x: minX, y: minY))
        path.addLine(to: CGPoint(x: minX, y: maxY))
        return path
    }
}
