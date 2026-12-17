import SwiftUI

// MARK: - macOS 26+ Liquid Glass Container & Modifiers with macOS 14–15 Material Fallbacks

public struct DormCastGlassContainer<Content: View>: View {
    private let spacing: CGFloat?
    private let content: () -> Content

    public init(spacing: CGFloat? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

public enum DormCastGlassTone {
    case regular
    case clear
}

private struct DormCastGlassCardModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let shape: S
    let tone: DormCastGlassTone
    let tint: Color?
    let interactive: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let base: Glass = tone == .clear ? .clear : .regular
            let tinted = tint.map { base.tint($0) } ?? base
            let configured = interactive ? tinted.interactive(true) : tinted
            content
                .glassEffect(configured, in: shape)
        } else {
            content
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(colorScheme == .dark ? 0.14 : 0.10))
                            }
                        }
                        .overlay {
                            shape.strokeBorder(
                                Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08),
                                lineWidth: 1
                            )
                        }
                }
        }
    }
}

private struct DormCastGlassButtonModifier: ViewModifier {
    let prominent: Bool
    let tint: Color?

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                if let tint {
                    content
                        .buttonStyle(.glassProminent)
                        .tint(tint)
                } else {
                    content
                        .buttonStyle(.glassProminent)
                }
            } else {
                if let tint {
                    content
                        .buttonStyle(.glass)
                        .tint(tint)
                } else {
                    content
                        .buttonStyle(.glass)
                }
            }
        } else {
            if prominent {
                if let tint {
                    content
                        .buttonStyle(.borderedProminent)
                        .tint(tint)
                } else {
                    content
                        .buttonStyle(.borderedProminent)
                }
            } else {
                content
                    .buttonStyle(.bordered)
            }
        }
    }
}

public extension View {
    func dormCastGlassCard(
        cornerRadius: CGFloat = 20,
        tone: DormCastGlassTone = .regular,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(
            DormCastGlassCardModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                tone: tone,
                tint: tint,
                interactive: interactive
            )
        )
    }

    func dormCastInteractiveGlass<S: InsettableShape>(
        in shape: S,
        tone: DormCastGlassTone = .regular,
        tint: Color? = nil
    ) -> some View {
        modifier(
            DormCastGlassCardModifier(
                shape: shape,
                tone: tone,
                tint: tint,
                interactive: true
            )
        )
    }

    func dormCastGlassButton(tint: Color? = nil) -> some View {
        modifier(DormCastGlassButtonModifier(prominent: false, tint: tint))
    }

    func dormCastGlassProminentButton(tint: Color? = nil) -> some View {
        modifier(DormCastGlassButtonModifier(prominent: true, tint: tint))
    }

    @ViewBuilder
    func dormCastGlassID<ID: Hashable & Sendable>(_ id: ID?, in namespace: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
    }

    @ViewBuilder
    func dormCastGlassUnion<ID: Hashable & Sendable>(id: ID?, namespace: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectUnion(id: id, namespace: namespace)
        } else {
            self
        }
    }

    @ViewBuilder
    func dormCastGlassTransitionMatched() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectTransition(.matchedGeometry)
        } else {
            self
        }
    }

    @ViewBuilder
    func dormCastGlassTransitionMaterialize() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectTransition(.materialize)
        } else {
            self
        }
    }

    @ViewBuilder
    func dormCastBackgroundExtension() -> some View {
        if #available(macOS 26.0, *) {
            self.backgroundExtensionEffect()
        } else {
            self
        }
    }
}

// MARK: - Ambient Artwork Backdrop

public struct AmbientArtworkBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    public let palette: DormCastThemePalette
    public let coverImage: NSImage?
    public let isLive: Bool

    public init(palette: DormCastThemePalette, coverImage: NSImage? = nil, isLive: Bool = false) {
        self.palette = palette
        self.coverImage = coverImage
        self.isLive = isLive
    }

    public var body: some View {
        let baseSurface = colorScheme == .dark ? palette.darkSurface : palette.lightSurface
        let accent = palette.accentColor(for: colorScheme)

        ZStack {
            baseSurface
                .ignoresSafeArea()

            if let coverImage {
                GeometryReader { proxy in
                    Image(nsImage: coverImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
                .blur(radius: 88)
                .opacity(colorScheme == .dark ? 0.34 : 0.22)
                .scaleEffect(1.18)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.9), value: palette)
            }

            if #available(macOS 15.0, *) {
                MeshGradient(
                    width: 3,
                    height: 3,
                    points: [
                        [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                        [0.0, 0.5], [0.45, 0.45], [1.0, 0.5],
                        [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
                    ],
                    colors: [
                        baseSurface, palette.ambientPrimary, baseSurface,
                        palette.ambientSecondary, accent.opacity(isLive ? 0.24 : 0.14), palette.ambientPrimary,
                        baseSurface, palette.ambientSecondary, baseSurface
                    ]
                )
                .opacity(colorScheme == .dark ? 0.85 : 0.72)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.85), value: palette)
            } else {
                ZStack {
                    RadialGradient(
                        colors: [palette.ambientPrimary, .clear],
                        center: .topLeading,
                        startRadius: 30,
                        endRadius: 560
                    )
                    RadialGradient(
                        colors: [palette.ambientSecondary, .clear],
                        center: .bottomTrailing,
                        startRadius: 40,
                        endRadius: 620
                    )
                }
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.85), value: palette)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .dormCastBackgroundExtension()
    }
}
