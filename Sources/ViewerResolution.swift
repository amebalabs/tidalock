import CoreGraphics
import Foundation

// MODE is negotiated only for adaptive Omarchy sessions. SIZE from the peer
// remains authoritative: a physical output can ignore the requested mode.
struct ViewerResolution {
  enum Policy: Int, CaseIterable {
    case display, window, fixed, singleScale

    static func choices(mac: Bool) -> [Self] {
      allCases.filter { !mac || $0 != .singleScale }
    }
    var title: String {
      switch self {
      case .display: return "Match Display"
      case .window: return "Match Window"
      case .fixed: return "Keep Current"
      case .singleScale: return "Match Display at 1×"
      }
    }
  }

  var policy = Policy.display {
    didSet { pending = nil }
  }
  private var sent: Data
  private var pending: (mode: Data, since: TimeInterval)?

  init(_ initial: Data) { sent = initial }

  static func mode(points: CGSize, scale backing: Int, hz: Int, policy: Policy = .display) -> Data? {
    // 1× trades Retina detail for fewer pixels without shrinking the workspace.
    let scale = policy == .singleScale ? 1 : backing
    guard (1...3).contains(scale), points.width.isFinite, points.height.isFinite,
      points.width > 0, points.height > 0 else { return nil }
    // Match backing pixels for the scaled mode, not the panel's EDID size.
    // Round in points first so both dimensions are divisible by the scale.
    let factor = min(1.0, 8192 / max(points.width, points.height) / CGFloat(scale),
                     sqrt(33_554_432 / (points.width * points.height)) / CGFloat(scale))
    let w = Int(points.width * factor) * scale
    let h = Int(points.height * factor) * scale
    guard w >= 320, h >= 320 else { return nil }
    return Data("MODE".utf8) + Data([UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8),
      UInt8(h & 255), UInt8(scale), UInt8(hz > 0 ? min(120, max(24, hz)) : 60)])
  }

  // Reconfiguring the virtual output needs a fresh keyframe. Only send a
  // settled size once; a minimized window or transition cancels pending work.
  mutating func request(_ mode: Data?, at now: TimeInterval) -> Data? {
    guard policy != .fixed, let mode, mode != sent else {
      pending = nil
      return nil
    }
    guard let candidate = pending, candidate.mode == mode else {
      pending = (mode, now)
      return nil
    }
    guard now - candidate.since >= 0.35 else { return nil }
    sent = mode
    pending = nil
    return mode
  }
}
