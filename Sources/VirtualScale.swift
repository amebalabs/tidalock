import CoreGraphics
import Foundation

extension DesktopExtent {
  static func matches4K(points: CGSize, scale: CGFloat) -> Bool {
    points.width * scale == CGFloat(fourK.w) && points.height * scale == CGFloat(fourK.h)
  }

  var streamName: String { self == .fourK ? "4K" : "5K" }
  var presets: [VirtualScale] {
    self == .fourK ? [.retina, .larger, .standard, .medium, .spacious]
      : [.larger, .standard, .medium, .spacious, .maximum]
  }
}

// Register both sets together so a retained display can reconnect to either
// stream size without removing the desktop or moving the user's windows.
enum VirtualScale: Int, CaseIterable {
  case retina = 1920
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
  private static let fourKKey = "virtualDesktopWidth4K"
  private static let last4K = "lastVirtualStream4K"

  static var lastExtent: DesktopExtent {
    UserDefaults.standard.bool(forKey: last4K) ? .fourK : .fiveK
  }

  static func preference(for extent: DesktopExtent = .fiveK, in defaults: UserDefaults = .standard) -> Self {
    let old = Self(rawValue: defaults.integer(forKey: key)) ?? .standard
    guard extent == .fourK else { return old == .retina ? .larger : old }
    if let saved = Self(rawValue: defaults.integer(forKey: fourKKey)), extent.presets.contains(saved) {
      return saved
    }
    // Keep the endpoints of the picker on first connecting a 4K viewer.
    if old == .larger { return .retina }
    return old == .maximum ? .spacious : old
  }

  func save(for extent: DesktopExtent, in defaults: UserDefaults = .standard) {
    guard extent.presets.contains(self) else { return }
    defaults.set(width, forKey: extent == .fourK ? Self.fourKKey : Self.key)
    defaults.set(extent == .fourK, forKey: Self.last4K)
  }

  static func identify(_ mode: CGDisplayMode) -> Self? {
    matching(
      width: mode.width, height: mode.height, pixelsWide: mode.pixelWidth,
      pixelsHigh: mode.pixelHeight)
  }

  // A readable mode outside our presets can still switch to Default. A
  // missing display or an unsettled WindowServer must wait for recovery.
  enum LiveMode {
    case unavailable, mirrored(VirtualScale?), independent(VirtualScale?)

    var scale: VirtualScale? {
      switch self {
      case .unavailable: return nil
      case .mirrored(let scale), .independent(let scale): return scale
      }
    }

    var isMirrored: Bool {
      if case .mirrored = self { return true }
      return false
    }

    func shouldTryDefault(for target: VirtualScale) -> Bool {
      guard case .independent(let current) = self else { return false }
      return target != .standard && current != target
    }
  }

  static func liveMode(_ display: CGDirectDisplayID) -> LiveMode {
    guard display != 0, CGDisplayIsActive(display) != 0 else { return .unavailable }
    let mode = CGDisplayCopyDisplayMode(display)
    if CGDisplayIsInMirrorSet(display) != 0 { return .mirrored(mode.flatMap(identify)) }
    guard let mode else { return .unavailable }
    return .independent(identify(mode))
  }

  static func current(_ display: CGDirectDisplayID) -> Self? {
    liveMode(display).scale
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
