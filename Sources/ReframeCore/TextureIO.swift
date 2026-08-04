import Foundation
import Metal
import CoreGraphics
import AppKit
import ImageIO

public enum TextureIOError: Error, LocalizedError {
    case loadFailed(URL)
    case exportFailed

    public var errorDescription: String? {
        switch self {
        case .loadFailed(let url): return "Failed to load image: \(url.path)"
        case .exportFailed: return "Failed to export texture"
        }
    }
}

public enum TextureIO {
    public static func loadTexture(from url: URL, device: MTLDevice) throws -> MTLTexture {
        guard let image = NSImage(contentsOf: url),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw TextureIOError.loadFailed(url)
        }
        return try makeTexture(from: cgImage, device: device)
    }

    public static func makeTexture(from cgImage: CGImage, device: MTLDevice) throws -> MTLTexture {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var raw = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: &raw,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw TextureIOError.loadFailed(URL(fileURLWithPath: "cgimage"))
        }
        // Draw upright into the bitmap. Combined with V-invert in Stitch.metal
        // this matches MAX2sphere's bottom-up face sampling and AVFoundation
        // CVPixelBuffer orientation (row 0 = top).
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw TextureIOError.loadFailed(URL(fileURLWithPath: "texture"))
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: raw,
            bytesPerRow: bytesPerRow
        )
        return texture
    }

    public static func makeSolidTexture(
        width: Int,
        height: Int,
        color: (UInt8, UInt8, UInt8, UInt8),
        device: MTLDevice
    ) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        let texture = device.makeTexture(descriptor: desc)!
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            // Pattern: vary by x so wrap seams are detectable
            let x = (i / 4) % width
            let stripe: UInt8 = (x / max(width / 12, 1)) % 2 == 0 ? 255 : 128
            pixels[i] = color.0 == 0 ? stripe : color.0
            pixels[i + 1] = color.1
            pixels[i + 2] = color.2
            pixels[i + 3] = color.3
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width * 4
        )
        return texture
    }

    public static func readPixels(_ texture: MTLTexture) -> [UInt8] {
        let bpp = 4
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * bpp)
        texture.getBytes(
            &bytes,
            bytesPerRow: texture.width * bpp,
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0
        )
        return bytes
    }

    public static func meanAbsDiff(a: [UInt8], b: [UInt8], width: Int, height: Int, centerFraction: Double = 0.7) -> Double {
        let marginX = Int(Double(width) * (1.0 - centerFraction) / 2.0)
        let marginY = Int(Double(height) * (1.0 - centerFraction) / 2.0)
        var sum = 0.0
        var count = 0.0
        for y in marginY..<(height - marginY) {
            for x in marginX..<(width - marginX) {
                let i = (y * width + x) * 4
                for c in 0..<3 {
                    sum += abs(Double(a[i + c]) - Double(b[i + c]))
                    count += 1
                }
            }
        }
        return count == 0 ? 0 : sum / count / 255.0
    }

    public static func writePNG(_ texture: MTLTexture, to url: URL) throws {
        let bgra = readPixels(texture)
        let width = texture.width
        let height = texture.height
        // Metal textures in this project are `.bgra8Unorm`. Convert to RGBA for PNG.
        var rgba = [UInt8](repeating: 0, count: bgra.count)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i] = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i]
            rgba[i + 3] = bgra[i + 3]
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
        else {
            throw TextureIOError.exportFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        if !CGImageDestinationFinalize(dest) {
            throw TextureIOError.exportFailed
        }
    }
}
