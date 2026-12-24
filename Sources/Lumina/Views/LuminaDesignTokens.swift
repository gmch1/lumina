import SwiftUI
import AppKit

/// Forces macOS native `.overlay` floating scrollbars (slim translucent pill by default, smoothly expands on hover,
/// zero opaque legacy gutter even when an external mouse is plugged in).
private struct OverlayScrollbarEnforcer: NSViewRepresentable {
    final class Coordinator {
        weak var hostView: NSView?
        var observer: NSObjectProtocol?

        func attach(to view: NSView) {
            hostView = view
            DispatchQueue.main.async { [weak self] in
                self?.enforceOverlayInWindow()
            }
            if observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.enforceOverlayInWindow()
                }
            }
        }

        private func enforceOverlayInWindow() {
            guard let view = hostView else { return }
            if let direct = view.enclosingScrollView {
                Self.applyOverlayStyle(direct)
            }
            if let root = view.window?.contentView ?? view.superview {
                Self.applyOverlayRecursively(in: root)
            }
        }

        private static func applyOverlayStyle(_ sv: NSScrollView) {
            if sv.scrollerStyle != .overlay {
                sv.scrollerStyle = .overlay
            }
            sv.autohidesScrollers = true
            sv.scrollerKnobStyle = .light
        }

        private static func applyOverlayRecursively(in view: NSView) {
            if let sv = view as? NSScrollView {
                applyOverlayStyle(sv)
            }
            for child in view.subviews {
                applyOverlayRecursively(in: child)
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.attach(to: nsView)
    }
}

extension View {
    /// Applies macOS floating overlay scrollbar styling (slim translucent pill, expands on hover, zero track).
    func luminaOverlayScrollbar() -> some View {
        self.background(OverlayScrollbarEnforcer().allowsHitTesting(false))
    }
}

/// Unified visual design tokens for Lumina (Mac Native SwiftUI).
/// Mirrored 1:1 with `:root` CSS custom properties in `RemoteWebUI.swift`.
enum LuminaUI {
    // MARK: - Typography Scale (7 discrete sizes, no ad-hoc fractions)
    enum Font {
        static let heroTitle = SwiftUI.Font.system(size: 32, weight: .bold, design: .rounded)
        static let sectionTitle = SwiftUI.Font.system(size: 20, weight: .bold)
        static let pageTitle = SwiftUI.Font.system(size: 18, weight: .bold)
        static let brandTitle = SwiftUI.Font.system(size: 16, weight: .bold, design: .rounded)
        static let cardTitle = SwiftUI.Font.system(size: 14, weight: .semibold)
        static let body = SwiftUI.Font.system(size: 14, weight: .regular)
        static let bodyMedium = SwiftUI.Font.system(size: 14, weight: .medium)
        static let callout = SwiftUI.Font.system(size: 13, weight: .medium)
        static let caption = SwiftUI.Font.system(size: 12, weight: .regular)
        static let captionMedium = SwiftUI.Font.system(size: 12, weight: .medium)
        static let badge = SwiftUI.Font.system(size: 11, weight: .bold, design: .rounded)
        static let micro = SwiftUI.Font.system(size: 11, weight: .medium)
        static let mono = SwiftUI.Font.system(size: 11, design: .monospaced)
    }

    // MARK: - Icon Scale (4pt grid)
    enum Icon {
        static let xs: CGFloat = 12
        static let sm: CGFloat = 14
        static let md: CGFloat = 18
        static let lg: CGFloat = 24
        static let empty: CGFloat = 44
    }

    // MARK: - Control & Button Sizes
    enum Control {
        static let topBarButton: CGFloat = 32
        static let playerButton: CGFloat = 36
        static let pillPadH: CGFloat = 22
        static let pillPadV: CGFloat = 10
        static let secondaryPillPadH: CGFloat = 16
        static let secondaryPillPadV: CGFloat = 10
    }

    // MARK: - Corner Radius Scale (4 tiers + Pill)
    enum Radius {
        static let xs: CGFloat = 6   // Micro tech pills
        static let sm: CGFloat = 8   // Inputs, segments, small alerts
        static let md: CGFloat = 12  // Media cards, settings cards, inner boxes
        static let lg: CGFloat = 16  // Overlays, modals, large containers
        static let hero: CGFloat = 20 // Hero banners
    }
}
