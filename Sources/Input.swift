import AppKit

extension UserDefaults {
  var omarchyPassthrough: Bool {
    get { bool(forKey: "omarchyPassthrough") }
    set { set(newValue, forKey: "omarchyPassthrough") }
  }
  var forwardSystemShortcuts: Bool {
    get { object(forKey: "forwardSystemShortcuts") as? Bool ?? true }
    set { set(newValue, forKey: "forwardSystemShortcuts") }
  }
}

// macOS applies one Natural Scrolling setting to every device before the viewer
// sees an event, while Hyprland has one for mice and one for touchpads.
enum ScrollReversal: String, CaseIterable {
  case wheel = "omarchyReverseWheel"
  case trackpad = "omarchyReverseTrackpad"

  // Trackpads and Magic Mouse scroll in gesture phases. Precise deltas alone
  // don't identify them because smooth-scrolling mice report those too.
  static func applies(gesture: Bool, in defaults: UserDefaults) -> Bool {
    defaults.bool(forKey: (gesture ? Self.trackpad : .wheel).rawValue)
  }
}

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
  // Older viewers send device-specific flag bits even in normal mode.
  // Only opt-in control events should use those bits for left/right keys.
  var physicalKeys: Bool? = nil
  // A tiled Linux viewer opts in on an authenticated pointer event. Older
  // hosts ignore this optional field and never emit unknown video records.
  var cursorShapes: Bool? = nil
  enum KeyboardRoute: Equatable {
    case mac, omarchy, passthrough(karabiner: Bool)
  }

  // Karabiner can finish enabling between a press and its release. Keep
  // repeats and key-up on the same wire key as the original key-down.
  struct HeldKeys {
    private var keys = [UInt16: UInt16]()

    mutating func track(_ input: inout Input, physical: UInt16) {
      guard input.kind == .keyDown || input.kind == .keyUp else { return }
      input.key = keys[physical] ?? input.key
      keys[physical] = input.kind == .keyDown ? input.key : nil
    }
  }

  // Control-Option-Escape hands the keyboard back to this Mac during
  // passthrough. Require exactly those modifiers so Linux keeps the rest.
  static func togglesRelease(_ event: NSEvent) -> Bool {
    event.type == .keyDown && event.keyCode == 53
      && event.modifierFlags.intersection([.command, .control, .option, .shift])
        == [.control, .option]
  }

  // Forward physical key codes and modifiers, never translated text. A
  // command equivalent can arrive without an event window in AppKit.
  static func keyboard(_ event: NSEvent, focused: Bool, route: KeyboardRoute) -> Input? {
    guard focused else { return nil }
    let kind: Kind
    switch event.type {
    case .keyDown: kind = .keyDown
    case .keyUp: kind = .keyUp
    case .flagsChanged: kind = .flags
    default: return nil
    }
    let flags = event.modifierFlags
    // Keep the existing local window shortcuts for reverse Omarchy sessions.
    if route == .omarchy && flags.contains(.command)
      && ([12, 13].contains(event.keyCode) || (event.keyCode == 3 && flags.contains(.control)))
    {
      return nil
    }
    // AppKit reports Caps Lock as a toggle. The Karabiner rule sends its
    // physical press and release as F20 so Linux can treat it as a held key.
    let bridge = route == .passthrough(karabiner: true) && event.keyCode == 90 && kind != .flags
    let input = Input(
      kind: kind, key: bridge ? 57 : event.keyCode, flags: UInt64(flags.rawValue),
      repeated: kind == .keyDown && event.isARepeat)
    return input.valid ? input : nil
  }

  mutating func readScroll(_ event: NSEvent, reversed: Bool = false) {
    kind = .scroll
    let scale = (event.hasPreciseScrollingDeltas ? 1.0 : 12.0) * (reversed ? -1 : 1)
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

// One serial writer per viewer owns the session's send counter. The UI and
// decoder can both enqueue work, so publish queue entries under the same lock
// that protects the last unsent move. Never hold the lock during socket I/O.
final class InputQueue {
  private final class Move {
    var input: Input
    init(_ input: Input) { self.input = input }
  }

  private let writer = DispatchQueue(label: "input", qos: .userInteractive)
  private let lock = NSLock()
  private var tail: Move?
  private let encoder = JSONEncoder()
  private let send: (Data) throws -> Void
  private let onError: (Error) -> Void

  init(send: @escaping (Data) throws -> Void, onError: @escaping (Error) -> Void) {
    self.send = send
    self.onError = onError
  }

  // ACKs, activity, mode messages and all other inputs are ordering barriers.
  func async(_ operation: @escaping () -> Void) {
    lock.withLock {
      tail = nil
      writer.async { operation() }
    }
  }

  func submit(_ packet: Data) {
    async {
      do { try self.send(packet) } catch { self.onError(error) }
    }
  }

  func submit(_ input: Input) {
    guard input.kind == .move else {
      async { self.write(input) }
      return
    }
    lock.withLock {
      if let tail, tail.input.flags == input.flags, tail.input.button == input.button,
        tail.input.physicalKeys == input.physicalKeys
      {
        var combined = input
        combined.dx += tail.input.dx
        combined.dy += tail.input.dy
        // Split long runs before accumulated deltas exceed protocol limits.
        if combined.valid {
          tail.input = combined
          return
        }
      }
      let move = Move(input)
      tail = move
      writer.async {
        let snapshot = self.lock.withLock {
          if self.tail === move { self.tail = nil }
          return move.input
        }
        self.write(snapshot)
      }
    }
  }

  private func write(_ input: Input) {
    do { try send(encoder.encode(input)) } catch { onError(error) }
  }
}

final class Control {
  private let post: (CGEvent) -> Void
  private(set) var keys = Set<UInt16>(), buttons = [UInt32: Input]()
  private var modifiers = Set<UInt16>()
  // AppKit pairs a press with its drags and release using this field, not
  // clickCount. Generate it locally, including for disconnect cleanup.
  private var pressNumbers = [UInt32: Int64]()
  private var nextPress: Int64 = 1
  var hasHeldInput: Bool { !keys.isEmpty || !buttons.isEmpty || !modifiers.isEmpty }

  init(post: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
    self.post = post
  }

  // Focus can be lost while Command or another modifier is held. Track only
  // momentary modifiers, never toggle Caps Lock when the viewer disconnects.
  private func trackModifier(_ message: Input) {
    let group: (mask: CGEventFlags, keys: [UInt16])
    switch message.key {
    case 54, 55: group = (.maskCommand, [54, 55])
    case 56, 60: group = (.maskShift, [56, 60])
    case 58, 61: group = (.maskAlternate, [58, 61])
    case 59, 62: group = (.maskControl, [59, 62])
    case 63: group = (.maskSecondaryFn, [63])
    default: return
    }
    if message.flags & group.mask.rawValue == 0 {
      modifiers.subtract(group.keys)
    } else if !modifiers.insert(message.key).inserted {
      // One side can come up while the other keeps the same aggregate flag.
      modifiers.remove(message.key)
    }
  }

  func apply(_ message: Input, to bounds: CGRect) {
    if message.kind == .release {
      release(bounds)
      return
    }
    guard let event = message.event(in: bounds) else { return }
    switch message.kind {
    case .flags: trackModifier(message)
    case .keyDown: keys.insert(message.key)
    case .keyUp: keys.remove(message.key)
    case .down:
      while pressNumbers.values.contains(nextPress) { advancePress() }
      pressNumbers[message.button] = nextPress
      advancePress()
      fallthrough
    case .drag, .up:
      guard let number = pressNumbers[message.button] else { return }
      event.setIntegerValueField(.mouseEventNumber, value: number)
      if message.kind == .up {
        pressNumbers.removeValue(forKey: message.button)
        buttons.removeValue(forKey: message.button)
      } else { buttons[message.button] = message }
    default: break
    }
    post(event)
  }
  private func advancePress() { nextPress = nextPress == Int16.max ? 1 : nextPress + 1 }

  func release(_ bounds: CGRect) {
    func releaseEvent(_ message: Input) {
      if let event = message.event(in: bounds) { post(event) }
    }
    for key in keys { releaseEvent(Input(kind: .keyUp, key: key)) }
    for key in modifiers { releaseEvent(Input(kind: .flags, key: key)) }
    for var m in buttons.values {
      m.kind = .up
      m.flags = 0
      apply(m, to: bounds)
    }
    keys.removeAll()
    modifiers.removeAll()
  }
}
