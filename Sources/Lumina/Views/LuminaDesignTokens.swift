import SwiftUI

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
