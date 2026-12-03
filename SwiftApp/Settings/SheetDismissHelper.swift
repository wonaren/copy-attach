import AppKit
import SwiftUI

struct SheetOutsideClickDetector: NSViewRepresentable {
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> SheetDetectorNSView {
        let view = SheetDetectorNSView()
        view.onDismiss = onDismiss
        return view
    }

    func updateNSView(_ nsView: SheetDetectorNSView, context: Context) {
        nsView.onDismiss = onDismiss
    }
}

@MainActor
final class SheetDetectorNSView: NSView {
    var onDismiss: (() -> Void)?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            setupMonitors()
        } else {
            removeMonitors()
        }
    }

    private func setupMonitors() {
        removeMonitors()

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, let sheetWindow = self.window else { return event }

            if NSApp.modalWindow != nil {
                return event
            }
            if let eventWindow = event.window {
                if eventWindow is NSOpenPanel || eventWindow is NSSavePanel {
                    return event
                }
                let className = String(describing: type(of: eventWindow))
                if className.contains("Menu") || className.contains("Popover") {
                    return event
                }
            }

            if event.window === sheetWindow {
                return event
            }

            DispatchQueue.main.async {
                self.onDismiss?()
            }

            if event.window === sheetWindow.sheetParent {
                return nil
            }
            return event
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, self.window != nil else { return }
            if NSApp.modalWindow != nil { return }
            DispatchQueue.main.async {
                self.onDismiss?()
            }
        }
    }

    private func removeMonitors() {
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }

    isolated deinit {
        removeMonitors()
    }
}

struct SheetDismissOnOutsideClickModifier: ViewModifier {
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content
            .background(SheetOutsideClickDetector(onDismiss: onDismiss))
            .background(
                Button("") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .frame(width: 0, height: 0)
            )
    }
}

extension View {
    func sheetDismissOnOutsideClick(onDismiss: @escaping () -> Void) -> some View {
        modifier(SheetDismissOnOutsideClickModifier(onDismiss: onDismiss))
    }

    @ViewBuilder
    func settingsPanel(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> some View) -> some View {
        if ReduceMotion.isOn {
            background(
                WindowPanelPresenter(isPresented: isPresented, content: AnyView(content())),
                alignment: .center
            )
        } else {
            sheet(isPresented: isPresented, content: content)
        }
    }
}

private struct WindowPanelPresenter: NSViewRepresentable {
    @Binding var isPresented: Bool
    let content: AnyView

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.setFrameSize(NSSize(width: 1, height: 1))
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if isPresented {
            guard context.coordinator.panel == nil else { return }
            let hosting = NSHostingView(rootView: content)
            hosting.safeAreaRegions = []
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 400),
                                styleMask: [.titled, .closable, .fullSizeContentView],
                                backing: .buffered,
                                defer: false)
            panel.title = "CopyAttach"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.titlebarSeparatorStyle = .none
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = NSColor(white: 0, alpha: 0.001)
            panel.animationBehavior = .none
            panel.collectionBehavior = [.fullScreenAuxiliary]
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 470, height: 400))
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
            context.coordinator.panel = panel
            context.coordinator.onClose = {
                DispatchQueue.main.async { isPresented = false }
            }
            context.coordinator.observer = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: panel,
                queue: .main
            ) { [weak coordinator = context.coordinator] _ in
                MainActor.assumeIsolated { coordinator?.onClose?() }
            }
            if let parent = nsView.window {
                let origin = NSPoint(x: parent.frame.midX - 235, y: parent.frame.midY - 200)
                panel.setFrameOrigin(origin)
            } else {
                panel.center()
            }
            panel.orderFrontRegardless()
            panel.makeKey()
        } else {
            context.coordinator.close()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var panel: NSPanel?
        var onClose: (() -> Void)?
        var observer: NSObjectProtocol?
        func close() {
            guard let panel else { return }
            self.panel = nil
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            panel.orderOut(nil)
            panel.close()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.close()
    }
}
