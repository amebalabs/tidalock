import CoreGraphics
import Foundation

// Logical workspace widths, in the order shown in the picker. The backing
// surface is always Retina. The capture and wire format remain 5120 × 2880.
enum VirtualScale: Int, CaseIterable {
  case larger = 2048
  case standard = 2560
  case medium = 2880
  case spacious = 3200
  case maximum = 3840

  var width: Int { rawValue }
  var height: Int { width * 9 / 16 }
  static var modeWidths: [UInt32] {
    ([standard] + allCases.filter { $0 != .standard }).map { UInt32($0.width) }
  }

  static func matching(width: Int, height: Int, pixelsWide: Int, pixelsHigh: Int) -> Self? {
    guard let scale = Self(rawValue: width), scale.height == height,
      pixelsWide == width * 2, pixelsHigh == height * 2
    else { return nil }
    return scale
  }

  static let key = "virtualDesktopWidth"
  static func preference(in defaults: UserDefaults = .standard) -> Self {
    Self(rawValue: defaults.integer(forKey: key)) ?? .standard
  }

  static func identify(_ mode: CGDisplayMode) -> Self? {
    matching(
      width: mode.width, height: mode.height, pixelsWide: mode.pixelWidth,
      pixelsHigh: mode.pixelHeight)
  }

  static func current(_ display: CGDirectDisplayID) -> Self? {
    guard display != 0, CGDisplayIsActive(display) != 0 else { return nil }
    return CGDisplayCopyDisplayMode(display).flatMap(identify)
  }

  // Only ever called with a display owned by the virtual host. Never change
  // the physical display or set a global/permanent display configuration.
  func apply(to display: CGDirectDisplayID) -> Bool {
    guard display != 0, CGDisplayIsActive(display) != 0 else { return false }
    if Self.current(display) == self { return true }
    guard CGDisplayIsInMirrorSet(display) == 0 else { return false }
    let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
    guard let modes = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode],
      let mode = modes.first(where: { Self.identify($0) == self }),
      CGDisplaySetDisplayMode(display, mode, nil) == .success
    else { return false }
    // WindowServer may still report the old mode until the next refresh.
    return true
  }
}

// Wait for the selected mode instead of repeatedly requesting it while
// WindowServer and ScreenCaptureKit converge on the same logical workspace.
struct ScaleTransition {
  let target: VirtualScale
  private var submitted = false

  init(_ target: VirtualScale) { self.target = target }

  mutating func ready(current: VirtualScale?, request: () -> Bool) -> Bool {
    if current == target { return true }
    if !submitted { submitted = request() }
    return false
  }
}
