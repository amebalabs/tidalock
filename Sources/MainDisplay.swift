import CoreGraphics
import Foundation

// Only the virtual host can opt in to moving the menu bar. Keep the original
// display for this sharing session, never a display ID from an earlier launch.
struct MainDisplay {
  static let key = "useTidalockAsMainDisplay"
  private enum Selection {
    case inactive, pending(CGDirectDisplayID), selected(previous: CGDirectDisplayID), overridden
  }
  private var selection = Selection.inactive

  var wantsMain: Bool {
    if case .overridden = selection { return false }
    return true
  }

  // Observe a manual change before a later hotplug obscures its cause.
  mutating func observe(virtual: CGDirectDisplayID, current: CGDirectDisplayID) {
    guard virtual != 0, current != 0 else { return }
    switch selection {
    case .selected where virtual != current: selection = .overridden
    case .pending(let prior) where virtual == current: selection = .selected(previous: prior)
    default: break
    }
  }

  mutating func update(
    enabled: Bool, virtual: CGDirectDisplayID, current: CGDirectDisplayID,
    topologyChanged: Bool = false,
    active: () -> [CGDirectDisplayID]? = MainDisplay.activeDisplays,
    activate: (CGDirectDisplayID) -> Bool
  ) -> Bool {
    guard virtual != 0, current != 0 else { return false }
    if !topologyChanged || current == virtual { observe(virtual: virtual, current: current) }
    if enabled {
      guard wantsMain, current != virtual else { return true }
      // Keep the initial display ID across temporary detachments. If it
      // hasn't returned by disconnect, restoreTarget picks an active one.
      let original: CGDirectDisplayID
      switch selection {
      case .pending(let id), .selected(let id): original = id
      case .inactive, .overridden: original = current
      }
      // The origin can settle after CGCompleteDisplayConfiguration returns.
      selection = .pending(original)
      guard activate(virtual) else { return false }
      selection = .selected(previous: original)
    } else {
      if current == virtual, case .selected(let previous) = selection {
        guard let ids = active(), let target = Self.restoreTarget(previous, virtual, ids),
          activate(target) else { return false }
      }
      selection = .inactive
    }
    return true
  }

  // False means another display is available but retaining this unreachable
  // virtual screen as primary would strand the menu bar during reconnect.
  mutating func restore(
    virtual: CGDirectDisplayID, current: CGDirectDisplayID,
    active: () -> [CGDirectDisplayID]? = MainDisplay.activeDisplays,
    activate: (CGDirectDisplayID) -> Bool = MainDisplay.activate
  ) -> Bool {
    guard current == virtual, virtual != 0, let ids = active(),
      ids.contains(where: { $0 != virtual }) else { return true }
    observe(virtual: virtual, current: current)
    guard case .selected = selection else { return false }
    return update(enabled: false, virtual: virtual, current: current, active: { ids }, activate: activate)
  }

  private static func restoreTarget(
    _ previous: CGDirectDisplayID, _ virtual: CGDirectDisplayID, _ ids: [CGDirectDisplayID]
  ) -> CGDirectDisplayID? {
    if ids.contains(previous), previous != virtual { return previous }
    return ids.first { $0 != virtual }
  }

  // Apply one translation to the entire desktop. This preserves where every
  // display sits relative to its neighbours, even with negative coordinates.
  static func translated(
    _ origins: [CGDirectDisplayID: CGPoint], main: CGDirectDisplayID
  ) -> [CGDirectDisplayID: CGPoint]? {
    guard let offset = origins[main] else { return nil }
    return origins.mapValues { CGPoint(x: $0.x - offset.x, y: $0.y - offset.y) }
  }

  static func activeDisplays() -> [CGDirectDisplayID]? {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0, count < 32
    else { return nil }
    var displays = Array(ids.prefix(Int(count)))
    // Prefer the built-in display when the previous monitor was unplugged.
    if let index = displays.firstIndex(where: { CGDisplayIsBuiltin($0) != 0 }) {
      displays.swapAt(0, index)
    }
    return displays
  }

  static func activate(_ target: CGDirectDisplayID) -> Bool {
    guard let displays = activeDisplays() else { return false }
    // Setting the origin of a mirrored screen would break its mirror set.
    guard displays.allSatisfy({ CGDisplayIsInMirrorSet($0) == 0 }) else { return false }
    let origins = Dictionary(uniqueKeysWithValues: displays.map { ($0, CGDisplayBounds($0).origin) })
    guard let layout = translated(origins, main: target) else { return false }
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
    for id in [target] + displays.filter({ $0 != target }) {
      guard let point = layout[id], let x = Int32(exactly: point.x), let y = Int32(exactly: point.y),
        CGConfigureDisplayOrigin(config, id, x, y) == .success
      else {
        CGCancelDisplayConfiguration(config)
        return false
      }
    }
    // kCGConfigureForAppOnly. macOS also reverts this if Tidalock exits.
    return CGCompleteDisplayConfiguration(config, []) == .success && CGMainDisplayID() == target
  }
}
