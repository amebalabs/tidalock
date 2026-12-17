import CoreGraphics
import Foundation

// Only the virtual host can opt in to moving the menu bar. Keep the original
// display for this sharing session, never a display ID from an earlier launch.
struct MainDisplay {
  static let key = "useTidalockAsMainDisplay"
  private var previous: CGDirectDisplayID?

  mutating func update(
    enabled: Bool, virtual: CGDirectDisplayID, current: CGDirectDisplayID,
    activate: (CGDirectDisplayID) -> Bool
  ) -> Bool {
    guard virtual != 0, current != 0 else { return false }
    if enabled {
      if current == virtual { return true }
      guard activate(virtual) else { return false }
      previous = current
    } else if let previous {
      // Respect a main display the user chose independently while sharing.
      if current == virtual && !activate(previous) { return false }
      self.previous = nil
    }
    return true
  }

  // Apply one translation to the entire desktop. This preserves where every
  // display sits relative to its neighbours, even with negative coordinates.
  static func translated(
    _ origins: [CGDirectDisplayID: CGPoint], main: CGDirectDisplayID
  ) -> [CGDirectDisplayID: CGPoint]? {
    guard let offset = origins[main] else { return nil }
    return origins.mapValues { CGPoint(x: $0.x - offset.x, y: $0.y - offset.y) }
  }

  static func activate(_ target: CGDirectDisplayID) -> Bool {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0, count < 32
    else { return false }
    let displays = ids.prefix(Int(count))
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
    return CGCompleteDisplayConfiguration(config, []) == .success
  }
}
