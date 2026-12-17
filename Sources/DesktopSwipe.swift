import CoreGraphics
import Foundation

// The viewer cannot read the paired Mac's Mission Control preferences.
// Match its bindings using only the existing, validated keyboard messages.
enum DesktopBinding: String, CaseIterable {
  case f12 = "remoteMissionControlF12"
  case option = "remoteSpacesWithOption"
}

enum RemoteDesktopAction: Int {
  case previous = 123, next = 124, appExpose = 125, missionControl = 126

  func inputs(using defaults: UserDefaults, heldCommand: UInt16? = nil) -> [Input] {
    let f12 = self == .missionControl && defaults.bool(forKey: DesktopBinding.f12.rawValue)
    let option = (self == .previous || self == .next)
      && defaults.bool(forKey: DesktopBinding.option.rawValue)
    let key: UInt16 = f12 ? 111 : UInt16(rawValue)
    var messages = [Input]()
    var flags = CGEventFlags()
    func modifier(_ code: UInt16, _ flag: CGEventFlags) {
      flags.formSymmetricDifference(flag)
      messages.append(Input(kind: .flags, key: code, flags: flags.rawValue))
    }
    // Command selects the destination. Keep it out of the host's shortcut
    // and restore it only if the viewer already forwarded a Command press.
    if let heldCommand { messages.append(Input(kind: .flags, key: heldCommand)) }
    if !f12 { modifier(59, .maskControl) }
    if option { modifier(58, .maskAlternate) }
    // macOS includes the function flag on the arrow or F-key itself.
    let keyFlags = flags.union(.maskSecondaryFn).rawValue
    messages.append(Input(kind: .keyDown, key: key, flags: keyFlags))
    messages.append(Input(kind: .keyUp, key: key, flags: keyFlags))
    if option { modifier(58, .maskAlternate) }
    if !f12 { modifier(59, .maskControl) }
    if let heldCommand { modifier(heldCommand, .maskCommand) }
    return messages
  }
}

// Keep the two existing preferences so upgrading preserves either routing choice.
enum SwipeMode: String, CaseIterable {
  case never = "Never"
  case withCommand = "With ⌘ Held"
  case withoutCommand = "Without ⌘ Held"

  static func selected(in defaults: UserDefaults) -> Self {
    guard defaults.bool(forKey: DesktopSwipe.preference) else { return .never }
    return defaults.bool(forKey: DesktopSwipe.requireCommand) ? .withCommand : .withoutCommand
  }

  func save(in defaults: UserDefaults) {
    defaults.set(self != .never, forKey: DesktopSwipe.preference)
    defaults.set(self == .withCommand, forKey: DesktopSwipe.requireCommand)
  }
}

// Native Spaces gestures go to the Dock before an NSView receives swipes.
// Undocumented field references: github.com/julienR2/spaceflick,
// github.com/oomol-lab/dockswipe and github.com/joshuarli/iss.
struct DesktopSwipe {
  static let preference = "forwardDesktopSwipes"
  static let requireCommand = "requireCommandForRemoteSwipes"
  static let conflicts: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
  static let gesture: UInt32 = 29
  static let dock: UInt32 = 30
  static let mask = (CGEventMask(1) << gesture) | (CGEventMask(1) << dock)

  enum Decision: Equatable {
    case local, consume, send(RemoteDesktopAction)
  }
  private enum Phase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }
  private enum Axis: Int64 {
    case horizontal = 1, vertical = 2
    func action(_ distance: Double) -> RemoteDesktopAction {
      switch self {
      case .horizontal: return distance > 0 ? .next : .previous
      case .vertical: return distance > 0 ? .missionControl : .appExpose
      }
    }
  }
  private var captured: Axis?
  private var cancelled = false
  private var progress = 0.0
  private var lastDockTime: CGEventTimestamp = 0

  mutating func route(
    _ event: CGEvent, eligible: @autoclosure () -> Bool, commandHeld: @autoclosure () -> Bool,
    requireCommand: @autoclosure () -> Bool = false
  ) -> Decision {
    let subtype = event.getIntegerValueField(CGEventField(rawValue: 110)!)
    if event.type.rawValue == Self.gesture {
      // Only swallow empty companion markers in an owned swipe. Keep
      // unrelated gestures local even if macOS dropped the last end event.
      guard captured != nil, subtype == 0, event.timestamp >= lastDockTime,
        event.timestamp - lastDockTime < 250_000_000 else { return .local }
      return .consume
    }
    guard event.type.rawValue == Self.dock, subtype == 23,
      let axis = Axis(rawValue: event.getIntegerValueField(CGEventField(rawValue: 123)!)),
      let phase = Phase(rawValue: event.getIntegerValueField(CGEventField(rawValue: 132)!))
    else { return .local }

    let allowed = event.flags.intersection(Self.conflicts).isEmpty && eligible()
    if phase == .began {
      // Ownership stays fixed until lift, even if Command changes mid-swipe.
      captured = nil
      guard allowed else { return .local }
      let command = event.flags.contains(.maskCommand) || commandHeld()
      guard command == requireCommand() else { return .local }
      captured = axis
      cancelled = false
      progress = 0
    }
    guard captured == axis else { return .local }
    // Expire abandoned gestures and keep partial swipes out of the Dock.
    if !allowed || (phase != .began && event.timestamp &- lastDockTime > 2_000_000_000) {
      cancelled = true
    }
    lastDockTime = event.timestamp
    if phase == .cancelled || cancelled {
      if phase == .ended || phase == .cancelled { captured = nil }
      return .consume
    }
    let distance = event.getDoubleValueField(CGEventField(rawValue: 124)!)
    if distance.isFinite && (phase != .ended || distance != 0) { progress = distance }
    guard phase == .ended else { return .consume }
    captured = nil

    // Accept a deliberate flick or a slow sweep. Ignore a short peek and
    // gestures that reverse toward the original desktop before release.
    let speed = event.getDoubleValueField(CGEventField(rawValue: axis == .horizontal ? 129 : 130)!)
    guard speed.isFinite else { return .consume }
    if abs(speed) >= 0.12 {
      if abs(progress) >= 0.1 && speed.sign != progress.sign { return .consume }
      return .send(axis.action(speed))
    }
    guard abs(progress) >= 0.35 else { return .consume }
    return .send(axis.action(progress))
  }
}
