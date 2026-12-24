import SwiftUI

/// Minimalist geometric brand icon matching Lumina's macOS AppIcon.
struct LuminaBrandMark: View {
    var size: CGFloat = 24

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.14, green: 0.19, blue: 0.30),
                            Color(red: 0.05, green: 0.06, blue: 0.10)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                        .stroke(.white.opacity(0.22), lineWidth: max(0.8, size * 0.03))
                )

            Circle()
                .stroke(.white.opacity(0.16), lineWidth: max(0.7, size * 0.035))
                .frame(width: size * 0.64, height: size * 0.64)

            Image(systemName: "play.fill")
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [.white, Color(red: 0.78, green: 0.93, blue: 1.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .offset(x: size * 0.03)
                .shadow(color: Color.cyan.opacity(0.55), radius: size * 0.12)
        }
        .frame(width: size, height: size)
    }
}
