import SwiftUI
import AppKit

/// Custom zero-track overlay NSScroller matching Antigravity's sleek scrollbar:
/// - Idle: slim 4.5pt rounded pill in muted translucent gray (`white 0.26`), zero background track/gutter.
/// - Hover / Drag: widens cleanly to 8.5pt (`white 0.40`) and shrinks back immediately on mouse exit.
private final class LuminaSlimScroller: NSScroller {
    private var isHovered = false
    private var isDraggingThumb = false
    private var hoverTrackingArea: NSTrackingArea?

    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingThumb = true
        needsDisplay = true
        super.mouseDown(with: event)
        isDraggingThumb = false
        // Re-check if pointer is still inside after drag ends
        if let win = window {
            let pt = convert(win.mouseLocationOutsideOfEventStream, from: nil)
            isHovered = bounds.contains(pt)
        } else {
            isHovered = false
        }
        needsDisplay = true
    }

    /// Never paint any opaque legacy track/gutter behind the knob.
    override func draw(_ dirtyRect: NSRect) {
        drawKnob()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Intentionally empty: zero background track or border line.
    }

    override func drawKnob() {
        let knobRect = rect(for: .knob)
        guard knobRect.height > 4, knobRect.width > 0 else { return }

        let expanded = isHovered || isDraggingThumb
        let targetWidth: CGFloat = expanded ? 8.5 : 4.5
        let rightInset: CGFloat = expanded ? 2.5 : 3.5
        let verticalInset: CGFloat = 2.0

        let pillHeight = max(24, knobRect.height - verticalInset * 2)
        let pillX = bounds.maxX - rightInset - targetWidth
        let pillY = knobRect.minY + verticalInset
        let pillRect = NSRect(x: pillX, y: pillY, width: targetWidth, height: pillHeight)

        let alpha: CGFloat = isDraggingThumb ? 0.48 : (isHovered ? 0.38 : 0.25)
        NSColor(white: 1.0, alpha: alpha).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: targetWidth / 2, yRadius: targetWidth / 2).fill()
    }
}

/// Installs `LuminaSlimScroller` on every `NSScrollView` in the current window/sheet and enforces
/// `.overlay` style even when an external mouse is connected.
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
            if sv.hasVerticalScroller, !(sv.verticalScroller is LuminaSlimScroller) {
                let slim = LuminaSlimScroller(frame: sv.verticalScroller?.frame ?? .zero)
                slim.scrollerStyle = .overlay
                sv.verticalScroller = slim
            }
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

/// Ref-counted pointing-hand cursor manager so nested clickable views (e.g. an info button inside a media card)
/// never flicker back to an arrow or leave a stuck cursor when a sheet/view disappears.
@MainActor
private final class PointingHandCursorManager {
    static let shared = PointingHandCursorManager()
    private var activeCount = 0

    func enter() {
        activeCount += 1
        if activeCount == 1 {
            NSCursor.pointingHand.set()
        }
    }

    func exit() {
        activeCount = max(0, activeCount - 1)
        if activeCount == 0 {
            NSCursor.arrow.set()
        }
    }
}

private struct PointingHandCursorModifier: ViewModifier {
    let enabled: Bool
    @State private var isInside = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                guard enabled else {
                    if isInside {
                        isInside = false
                        PointingHandCursorManager.shared.exit()
                    }
                    return
                }
                if hovering && !isInside {
                    isInside = true
                    PointingHandCursorManager.shared.enter()
                } else if !hovering && isInside {
                    isInside = false
                    PointingHandCursorManager.shared.exit()
                }
            }
            .onDisappear {
                if isInside {
                    isInside = false
                    PointingHandCursorManager.shared.exit()
                }
            }
    }
}

extension View {
    func luminaToolIcon() -> some View {
        let side = LuminaUI.Control.topBarButton
        return self.font(.system(size: LuminaUI.Icon.sm, weight: .medium))
            .frame(width: side, height: side)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.7))
            .contentShape(Circle())
    }

    func luminaActionLabel() -> some View {
        self.font(LuminaUI.Font.bodyMedium)
            .padding(.horizontal, 18)
            .frame(height: LuminaUI.Control.action)
            .contentShape(Capsule())
    }

    /// Applies macOS floating overlay scrollbar styling (slim translucent pill, expands on hover, zero track).
    func luminaOverlayScrollbar() -> some View {
        self.background(OverlayScrollbarEnforcer().allowsHitTesting(false))
    }

    /// Shows the macOS pointing-hand cursor on hover for clickable controls and cards.
    func pointingHandCursor(_ enabled: Bool = true) -> some View {
        self.modifier(PointingHandCursorModifier(enabled: enabled))
    }
}

/// Unified visual design tokens for Lumina (Mac Native SwiftUI).
/// Web and Android use the same control roles at platform-specific sizes.
enum LuminaUI {
    static let mint = Color(red: 0.33, green: 0.90, blue: 0.80)
    static let lavender = Color(red: 0.72, green: 0.71, blue: 1)
    static let canvas = Color(red: 0.035, green: 0.055, blue: 0.086)

    static func accent(isPrivate: Bool) -> Color {
        isPrivate ? lavender : mint
    }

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
        static let topBarButton: CGFloat = 34
        static let playerButton: CGFloat = 36
        static let action: CGFloat = 40
        static let transport: CGFloat = 48
        static let gap: CGFloat = 8
    }

    // MARK: - Corner Radius Scale (4 tiers + Pill)
    enum Radius {
        static let xs: CGFloat = 6   // Micro tech pills
        static let sm: CGFloat = 8   // Inputs, segments, small alerts
        static let md: CGFloat = 12  // Media cards, settings cards, inner boxes
        static let lg: CGFloat = 16  // Overlays, modals, large containers
        static let hero: CGFloat = 20 // Hero banners
    }

    // MARK: - Unified Card & Grid Geometry (identical across Flat & Folder views)
    enum Card {
        static let thumbHeight: CGFloat = 158
        static let folderTabHeight: CGFloat = 4
        static var folderThumbHeight: CGFloat { thumbHeight - folderTabHeight }
    }

    enum Grid {
        /// Adaptive 1fr-equivalent columns matching Web `.grid` (`minmax(250px, 1fr)`),
        /// ensuring 1-item and multi-item rows always render identical card widths.
        static let cardColumns: [GridItem] = [
            GridItem(.adaptive(minimum: 255), spacing: 20)
        ]
        static let rowSpacing: CGFloat = 24
    }
}
