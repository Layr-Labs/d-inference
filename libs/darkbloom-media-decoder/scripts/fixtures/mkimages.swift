import CoreGraphics
import Foundation
import ImageIO
// Writes the quadrant pattern (block level 130) as HEIC and AVIF, plain, with
// EXIF orientation 6, and (AVIF) with an alpha gradient.
let w = 128, h = 72
func pattern(alpha: Bool) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let quads: [(UInt8, UInt8, UInt8)] = [(220, 40, 40), (40, 200, 60), (40, 60, 210), (235, 235, 235)]
    for y in 0..<h { for x in 0..<w {
        var c = quads[(x >= w / 2 ? 1 : 0) + (y >= h / 2 ? 2 : 0)]
        if (56..<72).contains(x) && (28..<44).contains(y) { c = (130, 130, 130) }
        let a: UInt8 = alpha ? UInt8(255 - (x * 200 / (w - 1))) : 255
        let i = (y * w + x) * 4
        pixels[i] = c.0; pixels[i + 1] = c.1; pixels[i + 2] = c.2; pixels[i + 3] = a
    } }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: alpha ? CGImageAlphaInfo.last.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}
func write(_ name: String, _ type: String, _ image: CGImage, orientation: Int? = nil) {
    let url = URL(fileURLWithPath: name)
    let d = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)!
    var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.98]
    if let orientation { props[kCGImagePropertyOrientation] = orientation }
    CGImageDestinationAddImage(d, image, props as CFDictionary)
    print(name, CGImageDestinationFinalize(d))
}
write("quadrants.heic", "public.heic", pattern(alpha: false))
write("quadrants-orientation6.heic", "public.heic", pattern(alpha: false), orientation: 6)
write("quadrants.avif", "public.avif", pattern(alpha: false))
write("quadrants-orientation6.avif", "public.avif", pattern(alpha: false), orientation: 6)
write("alpha.avif", "public.avif", pattern(alpha: true))
write("alpha.heic", "public.heic", pattern(alpha: true))
