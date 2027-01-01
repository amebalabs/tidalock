import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ClipboardImage {
  static let limit = 32 * 1024 * 1024

  // Check dimensions before decoding. The wire carries one still PNG, never
  // a file reference, a multi-page TIFF or a pasteboard archived by an app.
  static func decode(_ data: Data, as type: UTType) -> CGImage? {
    guard !data.isEmpty, data.count <= (type == .png ? limit : 144 * 1024 * 1024),
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == type.identifier,
      CGImageSourceGetCount(source) == 1,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = properties[kCGImagePropertyPixelWidth] as? Int,
      let h = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...8192).contains(w), (1...8192).contains(h), w * h <= 33_554_432,
      let image = CGImageSourceCreateImageAtIndex(source, 0,
        [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { return nil }
    return image
  }

  static func png(_ image: CGImage) -> Data? {
    let output = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return output as Data
  }

  // A slow 5K encode must not overwrite a newer copy.
  static func copy(_ png: Data, to board: NSPasteboard, replacing count: Int) -> Bool {
    guard board.changeCount == count else { return false }
    board.prepareForNewContents(with: .currentHostOnly)
    return board.setData(png, forType: .png)
  }
}
