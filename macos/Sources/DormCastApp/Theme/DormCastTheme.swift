import AppKit
import CoreGraphics
import Foundation
import SwiftUI

public struct DormCastRGB: Equatable, Sendable {
    public var r: Double
    public var g: Double
    public var b: Double

    public init(r: Double, g: Double, b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    public var color: Color {
        Color(red: r / 255.0, green: g / 255.0, blue: b / 255.0)
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: 1.0)
    }
}

public struct DormCastThemePalette: Equatable, Sendable {
    public let isFromCover: Bool
    public let isMonochrome: Bool
    public let hueDegrees: Double
    public let accent: Color
    public let accentHover: Color
    public let accentSoft: Color
    public let accentBorder: Color
    public let inkOnAccent: Color
    public let ambientPrimary: Color
    public let ambientSecondary: Color
    public let coverGlow: Color
    public let darkSurface: Color
    public let lightSurface: Color

    public static let classic = DormCastThemePalette(
        isFromCover: false,
        isMonochrome: false,
        hueDegrees: 105,
        accent: Color(red: 201.0 / 255.0, green: 243.0 / 255.0, blue: 127.0 / 255.0),
        accentHover: Color(red: 215.0 / 255.0, green: 249.0 / 255.0, blue: 151.0 / 255.0),
        accentSoft: Color(red: 201.0 / 255.0, green: 243.0 / 255.0, blue: 127.0 / 255.0).opacity(0.16),
        accentBorder: Color(red: 201.0 / 255.0, green: 243.0 / 255.0, blue: 127.0 / 255.0).opacity(0.42),
        inkOnAccent: Color(red: 19.0 / 255.0, green: 32.0 / 255.0, blue: 14.0 / 255.0),
        ambientPrimary: Color(red: 112.0 / 255.0, green: 214.0 / 255.0, blue: 92.0 / 255.0).opacity(0.32),
        ambientSecondary: Color(red: 46.0 / 255.0, green: 138.0 / 255.0, blue: 96.0 / 255.0).opacity(0.26),
        coverGlow: Color(red: 201.0 / 255.0, green: 243.0 / 255.0, blue: 127.0 / 255.0).opacity(0.30),
        darkSurface: Color(red: 16.0 / 255.0, green: 22.0 / 255.0, blue: 18.0 / 255.0),
        lightSurface: Color(red: 241.0 / 255.0, green: 248.0 / 255.0, blue: 242.0 / 255.0)
    )

    public static func classicAdapted(for colorScheme: ColorScheme) -> DormCastThemePalette {
        if colorScheme == .dark {
            return .classic
        }
        return DormCastThemePalette(
            isFromCover: false,
            isMonochrome: false,
            hueDegrees: 105,
            accent: Color(red: 64.0 / 255.0, green: 145.0 / 255.0, blue: 38.0 / 255.0),
            accentHover: Color(red: 52.0 / 255.0, green: 128.0 / 255.0, blue: 28.0 / 255.0),
            accentSoft: Color(red: 124.0 / 255.0, green: 206.0 / 255.0, blue: 76.0 / 255.0).opacity(0.18),
            accentBorder: Color(red: 76.0 / 255.0, green: 162.0 / 255.0, blue: 46.0 / 255.0).opacity(0.36),
            inkOnAccent: .white,
            ambientPrimary: Color(red: 162.0 / 255.0, green: 235.0 / 255.0, blue: 128.0 / 255.0).opacity(0.36),
            ambientSecondary: Color(red: 124.0 / 255.0, green: 214.0 / 255.0, blue: 174.0 / 255.0).opacity(0.28),
            coverGlow: Color(red: 108.0 / 255.0, green: 198.0 / 255.0, blue: 72.0 / 255.0).opacity(0.26),
            darkSurface: Color(red: 16.0 / 255.0, green: 22.0 / 255.0, blue: 18.0 / 255.0),
            lightSurface: Color(red: 241.0 / 255.0, green: 248.0 / 255.0, blue: 242.0 / 255.0)
        )
    }

    public func accentColor(for colorScheme: ColorScheme) -> Color {
        if !isFromCover {
            return Self.classicAdapted(for: colorScheme).accent
        }
        return accent
    }

    public func inkColor(for colorScheme: ColorScheme) -> Color {
        if !isFromCover {
            return Self.classicAdapted(for: colorScheme).inkOnAccent
        }
        return inkOnAccent
    }
}

/// Swift port of `src/DormCast/wwwroot/theme.js` dynamic cover color extraction.
public enum DormCastCoverThemeExtractor {
    private static let sampleSize = 48
    private static let minAccentY = 0.31
    private static let maxAccentY = 0.74

    private struct HueBin {
        var r: Double = 0
        var g: Double = 0
        var b: Double = 0
        var w: Double = 0
        var count: Int = 0
    }

    public static func palette(from image: NSImage?, colorScheme: ColorScheme) -> DormCastThemePalette {
        guard let image,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let dominant = extractDominantColor(from: cgImage) else {
            return .classicAdapted(for: colorScheme)
        }
        return buildPalette(from: dominant.rgb, monochrome: dominant.monochrome, colorScheme: colorScheme)
    }

    public static func extractDominantColor(from cgImage: CGImage) -> (rgb: DormCastRGB, monochrome: Bool)? {
        let width = sampleSize
        let height = sampleSize
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var bins = Array(repeating: HueBin(), count: 36)
        var validPixels = 0
        var chromaticCount = 0
        var allR = 0.0, allG = 0.0, allB = 0.0, allW = 0.0

        for y in 0..<height {
            let dy = (Double(y) + 0.5) / Double(height) - 0.5
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let a = rgba[idx + 3]
                if a < 128 { continue }
                // Unpremultiply alpha safely
                let alphaScale = a < 255 ? 255.0 / Double(a) : 1.0
                let r = min(255.0, Double(rgba[idx]) * alphaScale)
                let g = min(255.0, Double(rgba[idx + 1]) * alphaScale)
                let b = min(255.0, Double(rgba[idx + 2]) * alphaScale)

                let dx = (Double(x) + 0.5) / Double(width) - 0.5
                let dist = min(1.0, hypot(dx, dy) * 2.0)
                let centerWeight = 0.72 + 0.28 * (1.0 - dist * dist)

                validPixels += 1
                allR += r * centerWeight
                allG += g * centerWeight
                allB += b * centerWeight
                allW += centerWeight

                let (h, s, l) = rgbToHsl(r: r, g: g, b: b)
                if s < 0.12 || l < 0.04 || l > 0.94 { continue }

                chromaticCount += 1
                let lPref = 1.0 - pow(abs(l - 0.5) * 2.0, 2.2) * 0.55
                let sPref = 0.25 + 0.75 * pow(s, 0.85)
                let w = centerWeight * lPref * sPref
                let binIdx = Int(floor(h / 10.0)) % 36
                bins[binIdx].r += r * w
                bins[binIdx].g += g * w
                bins[binIdx].b += b * w
                bins[binIdx].w += w
                bins[binIdx].count += 1
            }
        }

        guard validPixels > 0, allW > 0 else { return nil }

        if Double(chromaticCount) / Double(validPixels) < 0.04 {
            return (
                DormCastRGB(r: (allR / allW).rounded(), g: (allG / allW).rounded(), b: (allB / allW).rounded()),
                true
            )
        }

        var bestBin = 0
        var bestScore = -1.0
        for i in 0..<36 {
            let prev = bins[(i + 35) % 36]
            let curr = bins[i]
            let next = bins[(i + 1) % 36]
            let score = prev.w * 0.5 + curr.w + next.w * 0.5
            if score > bestScore {
                bestScore = score
                bestBin = i
            }
        }

        let cluster: [(HueBin, Double)] = [
            (bins[(bestBin + 35) % 36], 0.6),
            (bins[bestBin], 1.0),
            (bins[(bestBin + 1) % 36], 0.6)
        ]

        var sumR = 0.0, sumG = 0.0, sumB = 0.0, sumW = 0.0
        for (bin, factor) in cluster where bin.w > 0 {
            sumR += bin.r * factor
            sumG += bin.g * factor
            sumB += bin.b * factor
            sumW += bin.w * factor
        }
        guard sumW > 0 else { return nil }

        return (
            DormCastRGB(r: (sumR / sumW).rounded(), g: (sumG / sumW).rounded(), b: (sumB / sumW).rounded()),
            false
        )
    }

    public static func buildPalette(
        from dominant: DormCastRGB,
        monochrome: Bool,
        colorScheme: ColorScheme
    ) -> DormCastThemePalette {
        let hsl = rgbToHsl(r: dominant.r, g: dominant.g, b: dominant.b)
        let isMono = monochrome || hsl.s < 0.08
        let h = isMono ? 215.0 : hsl.h

        let surfS = isMono ? 0.04 : clamp(0.14 + hsl.s * 0.14, min: 0.14, max: 0.28)
        let darkSurfaceRgb = hslToRgb(h: h, s: surfS, l: 0.075)
        let lightSurfaceRgb = hslToRgb(h: h, s: isMono ? 0.04 : clamp(0.18 + hsl.s * 0.12, min: 0.16, max: 0.30), l: 0.955)

        let accentRgb: DormCastRGB
        let accentHoverRgb: DormCastRGB
        let inkRgb: DormCastRGB

        if isMono {
            if colorScheme == .dark {
                accentRgb = hslToRgb(h: h, s: 0.08, l: 0.84)
                accentHoverRgb = hslToRgb(h: h, s: 0.08, l: 0.91)
                inkRgb = hslToRgb(h: h, s: 0.14, l: 0.10)
            } else {
                accentRgb = hslToRgb(h: h, s: 0.10, l: 0.28)
                accentHoverRgb = hslToRgb(h: h, s: 0.10, l: 0.22)
                inkRgb = DormCastRGB(r: 255, g: 255, b: 255)
            }
        } else if colorScheme == .dark {
            let accentS = clamp(0.48 + hsl.s * 0.40, min: 0.50, max: 0.88)
            let baseL = clamp(0.65 + (hsl.l - 0.5) * 0.16, min: 0.58, max: 0.73)
            let accentL = calibrateAccentLightness(h: h, s: accentS, baseL: baseL)
            accentRgb = hslToRgb(h: h, s: accentS, l: accentL)
            accentHoverRgb = hslToRgb(
                h: h,
                s: clamp(accentS + 0.06, min: 0.50, max: 0.94),
                l: min(0.92, accentL + 0.07)
            )
            inkRgb = hslToRgb(h: h, s: clamp(accentS * 0.55, min: 0.22, max: 0.48), l: 0.09)
        } else {
            let accentS = clamp(0.52 + hsl.s * 0.36, min: 0.52, max: 0.88)
            let accentL = clamp(0.40 + (hsl.l - 0.5) * 0.10, min: 0.32, max: 0.46)
            accentRgb = hslToRgb(h: h, s: accentS, l: accentL)
            accentHoverRgb = hslToRgb(h: h, s: min(0.92, accentS + 0.05), l: max(0.24, accentL - 0.06))
            inkRgb = DormCastRGB(r: 255, g: 255, b: 255)
        }

        let secondaryHue = (h + 36).truncatingRemainder(dividingBy: 360)
        let secondaryRgb = hslToRgb(
            h: secondaryHue,
            s: isMono ? 0.08 : clamp(hsl.s * 0.72, min: 0.34, max: 0.78),
            l: colorScheme == .dark ? 0.42 : 0.68
        )

        return DormCastThemePalette(
            isFromCover: true,
            isMonochrome: isMono,
            hueDegrees: h,
            accent: accentRgb.color,
            accentHover: accentHoverRgb.color,
            accentSoft: accentRgb.color.opacity(colorScheme == .dark ? 0.18 : 0.14),
            accentBorder: accentRgb.color.opacity(0.44),
            inkOnAccent: inkRgb.color,
            ambientPrimary: accentRgb.color.opacity(colorScheme == .dark ? 0.34 : 0.30),
            ambientSecondary: secondaryRgb.color.opacity(colorScheme == .dark ? 0.28 : 0.24),
            coverGlow: accentRgb.color.opacity(isMono ? 0.18 : 0.32),
            darkSurface: darkSurfaceRgb.color,
            lightSurface: lightSurfaceRgb.color
        )
    }

    private static func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, v))
    }

    private static func rgbToHsl(r: Double, g: Double, b: Double) -> (h: Double, s: Double, l: Double) {
        let rn = clamp(r, min: 0, max: 255) / 255.0
        let gn = clamp(g, min: 0, max: 255) / 255.0
        let bn = clamp(b, min: 0, max: 255) / 255.0
        let maxC = max(rn, gn, bn)
        let minC = min(rn, gn, bn)
        let l = (maxC + minC) / 2.0
        let d = maxC - minC
        if d < 1e-6 { return (0, 0, l) }
        let s = l > 0.5 ? d / (2.0 - maxC - minC) : d / (maxC + minC)
        var h: Double
        if maxC == rn {
            h = ((gn - bn) / d + (gn < bn ? 6.0 : 0.0)) * 60.0
        } else if maxC == gn {
            h = ((bn - rn) / d + 2.0) * 60.0
        } else {
            h = ((rn - gn) / d + 4.0) * 60.0
        }
        return ((h + 360.0).truncatingRemainder(dividingBy: 360.0), s, l)
    }

    private static func hslToRgb(h: Double, s: Double, l: Double) -> DormCastRGB {
        let hue = (h.truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let sat = clamp(s, min: 0, max: 1)
        let light = clamp(l, min: 0, max: 1)
        let c = (1.0 - abs(2.0 * light - 1.0)) * sat
        let x = c * (1.0 - abs((hue / 60.0).truncatingRemainder(dividingBy: 2.0) - 1.0))
        let m = light - c / 2.0
        let (r1, g1, b1): (Double, Double, Double)
        switch hue {
        case ..<60: (r1, g1, b1) = (c, x, 0)
        case ..<120: (r1, g1, b1) = (x, c, 0)
        case ..<180: (r1, g1, b1) = (0, c, x)
        case ..<240: (r1, g1, b1) = (0, x, c)
        case ..<300: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        return DormCastRGB(
            r: ((r1 + m) * 255.0).rounded(),
            g: ((g1 + m) * 255.0).rounded(),
            b: ((b1 + m) * 255.0).rounded()
        )
    }

    private static func relativeLuminance(_ rgb: DormCastRGB) -> Double {
        func lin(_ c: Double) -> Double {
            let n = clamp(c, min: 0, max: 255) / 255.0
            return n <= 0.03928 ? n / 12.92 : pow((n + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(rgb.r) + 0.7152 * lin(rgb.g) + 0.0722 * lin(rgb.b)
    }

    private static func calibrateAccentLightness(h: Double, s: Double, baseL: Double) -> Double {
        var l = baseL
        let y0 = relativeLuminance(hslToRgb(h: h, s: s, l: l))
        if y0 < minAccentY {
            var lo = l
            var hi = 0.92
            for _ in 0..<14 {
                let mid = (lo + hi) / 2.0
                if relativeLuminance(hslToRgb(h: h, s: s, l: mid)) < minAccentY {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            l = hi
        } else if y0 > maxAccentY {
            var lo = 0.35
            var hi = l
            for _ in 0..<14 {
                let mid = (lo + hi) / 2.0
                if relativeLuminance(hslToRgb(h: h, s: s, l: mid)) > maxAccentY {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            l = lo
        }
        return l
    }
}
