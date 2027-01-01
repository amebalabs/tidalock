import AppKit

func testCursorShapes() throws {
  let header = Data("CURS".utf8)
  precondition(CursorShape.arrow.packet == header + Data([0]))
  for shape in CursorShape.allCases {
    let packet = shape.packet
    precondition(packet == header + Data([shape.rawValue]))
    precondition(CursorShape(packet: packet) == shape)
    precondition(CursorShape(packet: (Data([0]) + packet).dropFirst()) == shape)
  }
  precondition(CursorShape(packet: Data()) == nil)
  precondition(CursorShape(packet: header) == nil)
  precondition(CursorShape(packet: header + Data([0, 0])) == nil)
  precondition(CursorShape(packet: Data("CURX".utf8) + Data([0])) == nil)
  precondition(CursorShape(packet: header + Data([255])) == nil)

  // Exercise both singleton and snapshot matching without setting the system cursor.
  let samples: [(NSCursor, CursorShape)] = [
    (.arrow, .arrow), (.iBeam, .iBeam), (.pointingHand, .pointingHand),
    (.openHand, .openHand), (.closedHand, .closedHand), (.crosshair, .crosshair),
    (.resizeLeftRight, .resizeLeftRight), (.resizeUpDown, .resizeUpDown),
    (.dragCopy, .dragCopy), (.dragLink, .dragLink), (.operationNotAllowed, .operationNotAllowed),
  ]
  for (cursor, shape) in samples {
    precondition(CursorShape.matching(cursor) == shape)
    let snapshot = NSCursor(image: cursor.image, hotSpot: cursor.hotSpot)
    precondition(CursorShape.matching(snapshot) == shape)
  }
  precondition(CursorShape.matching(nil) == .arrow)
  let custom = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
    NSColor.magenta.setFill()
    NSBezierPath(rect: rect).fill()
    return true
  }
  precondition(CursorShape.matching(NSCursor(image: custom, hotSpot: .zero)) == .arrow)
  print("PASS native cursor snapshots, custom fallback and bounded cursor records")
}
