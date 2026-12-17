import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

public enum QrCodeGenerator {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    /// Generates a crisp QR code `NSImage` using `CIQRCodeGenerator` (ECC level M)
    /// matching `MainWindow.Sharing.cs` (`QRCodeGenerator.ECCLevel.M`).
    public static func generateImage(from text: String, size: CGFloat = 320) -> NSImage? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = text.data(using: .utf8) else {
            return nil
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let output = filter.outputImage else { return nil }

        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }

        let scale = max(1.0, floor(size / max(extent.width, extent.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        let image = NSImage(size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
        image.addRepresentation(rep)
        return image
    }
}
