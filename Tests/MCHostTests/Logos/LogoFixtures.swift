import CoreGraphics
import Foundation
import ImageIO
@testable import MCHost

/// Small images made in memory, for the logo tests.
enum LogoFixtures {
    /// A solid picture; `seed` changes its colour, so different seeds give different files.
    static func image(width: Int = 32, height: Int = 32, seed: Int = 1) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: CGFloat(seed % 7) / 7, green: CGFloat(seed % 5) / 5, blue: CGFloat(seed % 3) / 3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func png(width: Int = 32, height: Int = 32, seed: Int = 1) -> Data {
        LogoRasterizer.png(of: image(width: width, height: height, seed: seed))
    }

    static func encoded(_ image: CGImage, type: String) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func jpeg(width: Int = 48, height: Int = 24) -> Data {
        encoded(image(width: width, height: height, seed: 3), type: "public.jpeg")
    }

    /// An icon file holding a 128 and a 256 pixel image.
    static func icns() -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "com.apple.icns" as CFString, 2, nil)!
        CGImageDestinationAddImage(destination, image(width: 128, height: 128, seed: 4), nil)
        CGImageDestinationAddImage(destination, image(width: 256, height: 256, seed: 4), nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func svg(width: Int = 64, height: Int = 32, body: String = "") -> Data {
        Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)">
        <rect width="\(width)" height="\(height)" fill="#1e6fff"/>\(body)</svg>
        """.utf8)
    }

    /// A PNG padded past the source limit with a trailing text chunk's worth of bytes.
    static func oversized() -> Data {
        png() + Data(count: (1 << 20) + 1)
    }
}
