import AppKit

enum CursorShape: UInt8, CaseIterable {
  // Wire IDs. Only the shape travels; the viewer supplies its own native cursor.
  case arrow = 0, iBeam = 1, pointingHand = 2, openHand = 3, closedHand = 4
  case crosshair = 5, resizeLeftRight = 6, resizeUpDown = 7
  case resizeLeft = 8, resizeRight = 9, resizeUp = 10, resizeDown = 11
  case dragCopy = 12, dragLink = 13, operationNotAllowed = 14, contextualMenu = 15
  case verticalIBeam = 16, disappearingItem = 17

  private static let header = Data("CURS".utf8)

  var packet: Data {
    var data = Self.header
    data.append(rawValue)
    return data
  }

  init?(packet: Data) {
    guard packet.count == 5, packet.starts(with: Self.header), let id = packet.last else { return nil }
    self.init(rawValue: id)
  }

  var cursor: NSCursor {
    precondition(Thread.isMainThread)
    switch self {
    case .arrow: return .arrow
    case .iBeam: return .iBeam
    case .pointingHand: return .pointingHand
    case .openHand: return .openHand
    case .closedHand: return .closedHand
    case .crosshair: return .crosshair
    case .resizeLeftRight: return .resizeLeftRight
    case .resizeUpDown: return .resizeUpDown
    case .resizeLeft: return .resizeLeft
    case .resizeRight: return .resizeRight
    case .resizeUp: return .resizeUp
    case .resizeDown: return .resizeDown
    case .dragCopy: return .dragCopy
    case .dragLink: return .dragLink
    case .operationNotAllowed: return .operationNotAllowed
    case .contextualMenu: return .contextualMenu
    case .verticalIBeam: return .iBeamCursorForVerticalLayout
    case .disappearingItem: return .disappearingItem
    }
  }

  static func current() -> CursorShape {
    precondition(Thread.isMainThread)
    return matching(NSCursor.currentSystem)
  }

  static func matching(_ cursor: NSCursor?) -> CursorShape {
    precondition(Thread.isMainThread)
    guard let cursor else { return .arrow }
    if let match = standards.first(where: { $0.cursor === cursor }) { return match.shape }
    guard let pixels = pixels(cursor.image) else { return .arrow }
    return images[pixels] ?? .arrow
  }

  private static let standards = allCases.map { (shape: $0, cursor: $0.cursor) }
  private static let images: [Data: CursorShape] = {
    var result: [Data: CursorShape] = [:]
    for standard in standards {
      if let key = pixels(standard.cursor.image), result[key] == nil {
        result[key] = standard.shape
      }
    }
    return result
  }()

  // System snapshots need not share AppKit's cursor objects, image representations
  // or row layout. Compare bounded, consistently rendered pixels rather than TIFFs.
  private static func pixels(_ image: NSImage) -> Data? {
    guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let side = 32
    var data = Data(count: side * side * 4)
    let rendered = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
      guard let context = CGContext(
        data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
        bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
      return true
    }
    return rendered ? data : nil
  }
}
