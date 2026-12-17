import CoreGraphics
import Foundation

func testDesktopSwipes() throws {
  // Local events, never posted. Exercise the actual Core Graphics field
  // conversion as well as the gesture ownership and threshold decisions.
  func sample(
    _ phase: Int64, x: Double = 0, v: Double = 0, axis: Int64 = 1,
    subtype: Int64 = 23, flags: CGEventFlags = []
  ) -> CGEvent {
    let event = CGEvent(source: nil)!
    event.type = CGEventType(rawValue: 30)!
    event.flags = flags
    event.setIntegerValueField(CGEventField(rawValue: 110)!, value: subtype)
    event.setIntegerValueField(CGEventField(rawValue: 123)!, value: axis)
    event.setDoubleValueField(CGEventField(rawValue: 124)!, value: x)
    event.setDoubleValueField(CGEventField(rawValue: axis == 2 ? 130 : 129)!, value: v)
    event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
    return event
  }

  var swipe = DesktopSwipe()
  func route(_ event: CGEvent, eligible: Bool = true, command: Bool = false) -> DesktopSwipe.Decision {
    swipe.route(event, eligible: eligible, commandHeld: command)
  }
  func companion(_ start: CGEvent, subtype: Int64 = 0, delay: UInt64 = 1_000_000) -> CGEvent {
    let event = CGEvent(source: nil)!
    event.type = CGEventType(rawValue: 29)!
    event.timestamp = start.timestamp + delay
    event.setIntegerValueField(CGEventField(rawValue: 110)!, value: subtype)
    return event
  }
  let up = sample(1, axis: 2)
  precondition(DesktopSwipe.mask == (1 << 29) | (1 << 30))
  precondition(route(companion(up)) == .local)
  precondition(route(up) == .consume)
  precondition(route(companion(up)) == .consume)
  precondition(route(companion(up, subtype: 19)) == .local)
  precondition(route(companion(up, delay: 500_000_000)) == .local)
  precondition(route(sample(4, v: 1)) == .local)
  precondition(route(sample(4, v: 1, axis: 2)) == .send(.missionControl))
  precondition(route(companion(up)) == .local)
  precondition(route(up, command: true) == .local)
  precondition(route(companion(up)) == .local)
  precondition(route(sample(4, v: 1, axis: 2)) == .local)
  precondition(route(up) == .consume)
  precondition(route(sample(2, x: 0.5, axis: 2)) == .consume)
  precondition(route(sample(4, axis: 2)) == .send(.missionControl))
  precondition(route(up) == .consume)
  precondition(route(sample(4, v: -1, axis: 2)) == .send(.appExpose))
  precondition(route(up) == .consume)
  precondition(route(sample(8, x: 0.5, axis: 2)) == .consume)
  precondition(route(sample(4, v: 1, axis: 2)) == .local)
  let left = sample(1)
  precondition(route(left) == .consume)
  precondition(route(companion(left)) == .consume)
  precondition(route(sample(4, v: 1)) == .send(.next))
  precondition(route(sample(1, axis: 3)) == .local)
  precondition(route(sample(1, subtype: 19)) == .local)
  precondition(route(sample(1), eligible: false) == .local)
  precondition(route(sample(4, v: 2)) == .local)
  precondition(route(sample(1), command: true) == .local)
  precondition(route(sample(2, x: 0.6)) == .local)
  precondition(route(sample(4, v: 1)) == .local)
  precondition(route(sample(1, flags: .maskCommand)) == .local)
  precondition(route(sample(4, v: -2)) == .local)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(2, x: 0.09)) == .consume)
  precondition(route(sample(4, v: 1.4), command: true) == .send(.next))
  precondition(route(sample(4, v: 1.4)) == .local)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(2, x: -0.6)) == .consume)
  precondition(route(sample(4, v: -0.01)) == .send(.previous))
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(4, x: 0.08, v: 0.01)) == .consume)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(4, x: 0.4, v: -0.6)) == .consume)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(8, x: 0.7)) == .consume)
  precondition(route(sample(4, v: 0.5)) == .local)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(4, v: 2), eligible: false) == .consume)

  precondition(route(sample(1)) == .consume)
  precondition(route(sample(2, x: 0.3), eligible: false) == .consume)
  precondition(route(sample(2, x: 0.4)) == .consume)
  precondition(route(sample(4, v: 2)) == .consume)
  precondition(route(sample(1)) == .consume)
  precondition(route(sample(4, v: -2)) == .send(.previous))

  func inverted(_ event: CGEvent, command: Bool = false) -> DesktopSwipe.Decision {
    swipe.route(event, eligible: true, commandHeld: command, requireCommand: true)
  }
  for (axis, speed, action): (Int64, Double, RemoteDesktopAction) in [
    (1, -1, .previous), (1, 1, .next), (2, 1, .missionControl), (2, -1, .appExpose),
  ] {
    let start = sample(1, axis: axis)
    precondition(inverted(start) == .local)
    precondition(inverted(companion(start)) == .local)
    precondition(inverted(sample(4, v: speed, axis: axis), command: true) == .local)
    precondition(inverted(start, command: true) == .consume)
    precondition(inverted(companion(start)) == .consume)
    precondition(inverted(sample(4, v: speed, axis: axis)) == .send(action))
    precondition(inverted(sample(1, axis: axis, flags: .maskCommand)) == .consume)
    precondition(inverted(sample(8, axis: axis)) == .consume)
  }

  for flag: CGEventFlags in [.maskControl, .maskAlternate, .maskShift] {
    precondition(route(sample(1, flags: flag)) == .local)
    precondition(route(sample(1)) == .consume)
    precondition(route(sample(2, x: 0.6, flags: flag)) == .consume)
    precondition(route(sample(4, v: 1)) == .consume)
  }
  let began = sample(1), stale = sample(4, v: 1)
  stale.timestamp = began.timestamp + 3_000_000_000
  precondition(route(began) == .consume && route(stale) == .consume)

  let suite = "Tidalock.DesktopTests." + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  precondition(SwipeMode.selected(in: defaults) == .never)
  defaults.set(true, forKey: DesktopSwipe.preference)
  precondition(SwipeMode.selected(in: defaults) == .withoutCommand)
  defaults.set(true, forKey: DesktopSwipe.requireCommand)
  precondition(SwipeMode.selected(in: defaults) == .withCommand)
  for mode in SwipeMode.allCases {
    mode.save(in: defaults)
    precondition(SwipeMode.selected(in: defaults) == mode)
  }
  let decoder = JSONDecoder(), encoder = JSONEncoder()
  for (action, arrow): (RemoteDesktopAction, UInt16) in [
    (.previous, 123), (.next, 124), (.appExpose, 125), (.missionControl, 126),
  ] {
    var events = [CGEvent]()
    let control = Control { events.append($0) }
    for input in action.inputs(using: defaults) {
      let message = try decoder.decode(Input.self, from: encoder.encode(input))
      precondition(message.valid)
      control.apply(message, to: .zero)
    }
    precondition(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    let codes = events.map { $0.getIntegerValueField(.keyboardEventKeycode) }
    precondition(codes == [59, Int64(arrow), Int64(arrow), 59])
    precondition(events.first?.flags == .maskControl)
    precondition(events[1].flags.rawValue == 0x840000 && events[2].flags == events[1].flags)
    precondition(events.last?.flags.rawValue == 0 && !control.hasHeldInput)
  }
  defaults.set(true, forKey: DesktopBinding.f12.rawValue)
  defaults.set(true, forKey: DesktopBinding.option.rawValue)
  for (action, keys, flags): (RemoteDesktopAction, [UInt16], [UInt64]) in [
    (.missionControl, [111, 111], [0x800000, 0x800000]),
    (.previous, [59, 58, 123, 123, 58, 59], [0x40000, 0xc0000, 0x8c0000, 0x8c0000, 0x40000, 0]),
    (.next, [59, 58, 124, 124, 58, 59], [0x40000, 0xc0000, 0x8c0000, 0x8c0000, 0x40000, 0]),
    (.appExpose, [59, 125, 125, 59], [0x40000, 0x840000, 0x840000, 0]),
  ] {
    let inputs = action.inputs(using: defaults)
    precondition(inputs.map(\.key) == keys && inputs.map(\.flags) == flags)
    var events = [CGEvent]()
    let control = Control { events.append($0) }
    for input in inputs { control.apply(input, to: .zero) }
    precondition(events.map { $0.flags.rawValue } == flags)
    precondition(events.filter { $0.type == .keyDown }.count == 1)
    precondition(events.filter { $0.type == .keyUp }.count == 1 && !control.hasHeldInput)
    for command: UInt16 in [54, 55] {
      let withCommand = action.inputs(using: defaults, heldCommand: command)
      precondition(withCommand.map(\.key) == [command] + keys + [command])
      precondition(withCommand.map(\.flags) == [0] + flags + [CGEventFlags.maskCommand.rawValue])
      for input in withCommand { control.apply(input, to: .zero) }
      precondition(control.hasHeldInput)
      control.apply(Input(kind: .flags, key: command), to: .zero)
      precondition(!control.hasHeldInput)
    }
  }
  print("PASS desktop swipes, Command bypass, cancellation and alternate Mac shortcuts")
}
