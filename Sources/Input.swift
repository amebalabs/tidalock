import AppKit

// Never deserialize an opaque event from another process. Rebuild the small set
// of supported event types with the receiving Mac's own routing information.
struct Input: Codable {
  enum Kind: String, Codable { case down, up, drag, move, scroll, keyDown, keyUp, flags, release }
  var kind: Kind
  var x = 0.0, y = 0.0
  var button: UInt32 = 0
  var clicks = 1
  var key: UInt16 = 0
  var flags: UInt64 = 0
  var dx = 0.0, dy = 0.0
  var phase: Int64 = 0, momentum: Int64 = 0
  var repeated = false
  mutating func readScroll(_ event: NSEvent) {
    kind = .scroll
    let scale = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
    dx = event.scrollingDeltaX * scale
    dy = event.scrollingDeltaY * scale
    // Core Graphics and AppKit use different raw phase values. Round-trip
    // the Core Graphics values, including zero-distance end events.
    phase = event.cgEvent?.getIntegerValueField(.scrollWheelEventScrollPhase) ?? 0
    momentum = event.cgEvent?.getIntegerValueField(.scrollWheelEventMomentumPhase) ?? 0
  }
  var valid: Bool {
    (0...1).contains(x) && (0...1).contains(y) && abs(dx) <= 65536 && abs(dy) <= 65536
      && button <= 31 && (0...32).contains(clicks) && key <= 255 && (0...255).contains(phase)
      && (0...255).contains(momentum)
  }
  func event(in bounds: CGRect) -> CGEvent? {
    guard valid else { return nil }
    let location = CGPoint(
      x: bounds.minX + min(x * bounds.width, bounds.width - 0.01),
      y: bounds.minY + min(y * bounds.height, bounds.height - 0.01))
    let cg: CGEvent?
    switch kind {
    case .release: return nil
    case .keyDown, .keyUp, .flags:
      cg = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: kind == .keyDown)
      if kind == .flags { cg?.type = .flagsChanged }
      cg?.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    case .scroll:
      cg = CGEvent(
        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy.rounded()),
        wheel2: Int32(dx.rounded()), wheel3: 0)
      cg?.location = location
      cg?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
      cg?.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
      cg?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
      cg?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy / 10)
      cg?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx / 10)
    default:
      let type: CGEventType
      let index = min(Int(button), 2)
      switch kind {
      case .down: type = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown][index]
      case .up: type = [CGEventType.leftMouseUp, .rightMouseUp, .otherMouseUp][index]
      case .drag:
        type = [CGEventType.leftMouseDragged, .rightMouseDragged, .otherMouseDragged][index]
      default: type = .mouseMoved
      }
      cg = CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: location,
        mouseButton: CGMouseButton(rawValue: button) ?? .left)
      cg?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
      cg?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
      cg?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
      cg?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
    }
    cg?.flags = CGEventFlags(rawValue: flags).intersection([
      .maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn, .maskAlphaShift,
      .maskNumericPad,
    ])
    return cg
  }
}
final class Control {
  var keys = Set<UInt16>(), buttons = [UInt32: Input]()
  func apply(_ message: Input, to bounds: CGRect) {
    if message.kind == .release {
      release(bounds)
      return
    }
    guard let event = message.event(in: bounds) else { return }
    switch message.kind {
    case .keyDown: keys.insert(message.key)
    case .keyUp: keys.remove(message.key)
    case .down, .drag: buttons[message.button] = message
    case .up: buttons.removeValue(forKey: message.button)
    default: break
    }
    event.post(tap: .cghidEventTap)
  }
  func release(_ bounds: CGRect) {
    for key in keys { Input(kind: .keyUp, key: key).event(in: bounds)?.post(tap: .cghidEventTap) }
    for var m in buttons.values {
      m.kind = .up
      m.flags = 0
      m.event(in: bounds)?.post(tap: .cghidEventTap)
    }
    keys.removeAll()
    buttons.removeAll()
  }
}
