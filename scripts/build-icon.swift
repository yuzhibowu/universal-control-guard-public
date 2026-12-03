// Convert the generated logo into the same PNG-backed ICNS size layers
// used by the user's HEVC Alpha app. No external image libraries required.
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: build-icon source.png AppIcon.icns\n", stderr)
    exit(64)
}
let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      image.width == image.height else {
    fputs("Logo must be a readable square image\n", stderr)
    exit(65)
}
let layers: [(String, Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64), ("ic07", 128),
    ("ic08", 256), ("ic09", 512), ("ic10", 1024)
]
func appendLength(_ length: UInt32, to bytes: inout Data) {
    var bigEndian = length.bigEndian
    withUnsafeBytes(of: &bigEndian) { bytes.append(contentsOf: $0) }
}
var chunks = Data()
for (type, side) in layers {
    guard let context = CGContext(data: nil, width: side, height: side,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Cannot allocate image context")
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
    guard let rendered = context.makeImage() else { fatalError("Cannot render icon") }
    let png = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Cannot create PNG")
    }
    CGImageDestinationAddImage(destination, rendered, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot encode PNG") }
    chunks.append(contentsOf: type.utf8)
    appendLength(UInt32(png.length + 8), to: &chunks)
    chunks.append(png as Data)
}
var container = Data("icns".utf8)
appendLength(UInt32(chunks.count + 8), to: &container)
container.append(chunks)
try container.write(to: outputURL, options: .atomic)
print("ICNS layers: 16, 32, 64, 128, 256, 512, 1024")
