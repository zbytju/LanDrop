import SwiftUI
import CoreImage.CIFilterBuiltins
import AppKit

struct QRCodeImageView: View {
    let content: String
    let size: CGFloat

    private static let sharedContext = CIContext()
    private static let cache = NSCache<NSString, NSImage>()

    var body: some View {
        if let nsImage = Self.cachedQR(from: content, size: size) {
            Image(nsImage: nsImage)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .padding(12)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: size, height: size)
                .overlay(Text("无法生成二维码").font(.caption))
        }
    }

    private static func cachedQR(from string: String, size: CGFloat) -> NSImage? {
        let key = "\(string)|\(Int(size))" as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = sharedContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        let img = NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
        cache.setObject(img, forKey: key)
        return img
    }
}

struct Formatters {
    static let byteCount: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    static func bytes(_ value: Int64) -> String {
        byteCount.string(fromByteCount: value)
    }

    static func speed(_ bytesPerSec: Double) -> String {
        guard bytesPerSec > 1 else { return "--" }
        return "\(byteCount.string(fromByteCount: Int64(bytesPerSec)))/s"
    }
}
