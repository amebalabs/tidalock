import CoreGraphics
import Foundation

// Use the same Control + arrow shortcuts that macOS exposes for Spaces.
// Existing Mac hosts can receive them without negotiating a new packet type.
enum RemoteDesktopAction: Int {
  case previous = 123, next = 124, missionControl = 126

  var inputs: [Input] {
    let control = CGEventFlags.maskControl.rawValue
    let arrow = UInt16(rawValue)
    return [
      Input(kind: .flags, key: 59, flags: control),
      Input(kind: .keyDown, key: arrow, flags: control),
      Input(kind: .keyUp, key: arrow, flags: control),
      Input(kind: .flags, key: 59),
    ]
  }
}

// macOS delivers native Spaces gestures to the Dock, before an NSView
// receives swipes. These fields are undocumented. Only accept the known
// horizontal Dock swipe layout. Leave all other gestures with macOS.
// Field references: github.com/julienR2/spaceflick and github.com/oomol-lab/dockswipe
struct DesktopSwipe {
  static let preference = "forwardDesktopSwipes"
  static let eventType: UInt32 = 30

  enum Decision: Equatable {
    case local, consume, send(RemoteDesktopAction)
  }
  private enum Phase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }
  private enum Owner { case local, remote, cancelled }
  private var owner = Owner.local
  private var progress = 0.0

  mutating func route(
    _ event: CGEvent, eligible: Bool, commandHeld: @autoclosure () -> Bool
  ) -> Decision {
    guard event.type.rawValue == Self.eventType,
      event.getIntegerValueField(CGEventField(rawValue: 110)!) == 23,
      event.getIntegerValueField(CGEventField(rawValue: 123)!) == 1,
      let phase = Phase(rawValue: event.getIntegerValueField(CGEventField(rawValue: 132)!))
    else { return .local }

    if phase == .began {
      // Ownership stays fixed until lift, even if Command changes mid-swipe.
      owner = eligible && !event.flags.contains(.maskCommand) && !commandHeld() ? .remote : .local
      progress = 0
    }
    guard owner != .local else { return .local }
    // Once the Dock missed the start, never pass it a partial gesture.
    if !eligible { owner = .cancelled }
    if phase == .cancelled || owner == .cancelled {
      if phase == .ended || phase == .cancelled { owner = .local }
      return .consume
    }
    let distance = event.getDoubleValueField(CGEventField(rawValue: 124)!)
    if distance.isFinite && (phase != .ended || distance != 0) { progress = distance }
    guard phase == .ended else { return .consume }
    owner = .local

    // Accept a deliberate flick or a slow sweep. Ignore a short peek and
    // gestures that reverse toward the original desktop before release.
    let speed = event.getDoubleValueField(CGEventField(rawValue: 129)!)
    guard speed.isFinite else { return .consume }
    if abs(speed) >= 0.12 {
      if abs(progress) >= 0.1 && speed.sign != progress.sign { return .consume }
      return .send(speed > 0 ? .next : .previous)
    }
    guard abs(progress) >= 0.35 else { return .consume }
    return .send(progress > 0 ? .next : .previous)
  }
}
