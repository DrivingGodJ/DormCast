import SwiftUI

/// One backdrop behind native controls. No material or opaque panel per section.
struct AmbientArtworkBackdrop: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    let palette: DormCastThemePalette
    let coverImage: NSImage?

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            if !reduceTransparency {
                if let coverImage {
                    GeometryReader { proxy in
                        Image(nsImage: coverImage)
                            .resizable()
                            .scaledToFill()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                            .blur(radius: 90, opaque: true)
                            .opacity(scheme == .dark ? 0.18 : 0.12)
                    }
                }
                LinearGradient(colors: [coverImage == nil ? Color.accentColor.opacity(0.07) : palette.ambientPrimary.opacity(0.45),
                                        .clear, Color.accentColor.opacity(0.025)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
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
