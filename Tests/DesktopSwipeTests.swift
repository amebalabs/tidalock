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
    event.setDoubleValueField(CGEventField(rawValue: 129)!, value: v)
    event.setIntegerValueField(CGEventField(rawValue: 132)!, value: phase)
    return event
  }

  var swipe = DesktopSwipe()
  func route(_ event: CGEvent, eligible: Bool = true, command: Bool = false) -> DesktopSwipe.Decision {
    swipe.route(event, eligible: eligible, commandHeld: command)
  }
  precondition(route(sample(1, axis: 2)) == .local)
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

  let decoder = JSONDecoder(), encoder = JSONEncoder()
  for (action, arrow): (RemoteDesktopAction, UInt16) in [
    (.previous, 123), (.next, 124), (.missionControl, 126),
  ] {
    var events = [CGEvent]()
    let control = Control { events.append($0) }
    for input in action.inputs {
      let message = try decoder.decode(Input.self, from: encoder.encode(input))
      precondition(message.valid)
      control.apply(message, to: .zero)
    }
    precondition(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    let codes = events.map { $0.getIntegerValueField(.keyboardEventKeycode) }
    precondition(codes == [59, Int64(arrow), Int64(arrow), 59])
    precondition(events.prefix(3).allSatisfy { $0.flags == .maskControl })
    precondition(events.last?.flags.rawValue == 0 && !control.hasHeldInput)
  }
  print("PASS native desktop swipes, Command bypass, cancellation and remote Spaces shortcuts")
}
