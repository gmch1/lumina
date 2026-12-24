import SwiftUI

/// Floating Apple TV style "Up Next" countdown card shown near episode completion.
struct PlayerUpNextCard: View {
    let nextEpisode: MediaItem
    let countdown: Int
    let onPlayNow: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            LocalThumbnailImage(path: nextEpisode.thumbnailPath)
                .frame(width: 112, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: LuminaUI.Radius.sm, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text("即将播放下一集 · \(countdown)s")
                    .font(LuminaUI.Font.captionMedium)
                    .foregroundStyle(.white.opacity(0.72))
                Text(nextEpisode.title)
                    .font(LuminaUI.Font.cardTitle)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Button("立即播放", action: onPlayNow)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                    Button("取消", action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: LuminaUI.Radius.lg, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: LuminaUI.Radius.lg, style: .continuous).stroke(.white.opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 20, y: 8)
    }
}
