import SwiftUI

/// One backdrop behind native controls. No material or opaque panel per section.
struct AmbientArtworkBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    let palette: DormCastThemePalette
    let hasArtwork: Bool

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency {
                // A subtle wash sampled from the artwork keeps controls readable
                // without blurring or redrawing a full-size album image as it scrolls.
                LinearGradient(
                    colors: !hasArtwork
                        ? [Color.accentColor.opacity(0.065), .clear]
                        : [palette.ambientPrimary.opacity(scheme == .dark ? 0.66 : 0.50),
                           .clear, palette.ambientSecondary.opacity(0.38)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct PlaybackArtwork: View {
    let cover: NSImage?
    let side: CGFloat

    var body: some View {
        Group {
            if let cover {
                Image(nsImage: cover).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.07)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note")
                        .font(.system(size: side * 0.34, weight: .medium))
                        .foregroundStyle(.tint)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: Color.black.opacity(cover == nil ? 0 : 0.13), radius: 10, y: 4)
        .accessibilityLabel("专辑封面")
    }
}
