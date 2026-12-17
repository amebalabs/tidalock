import Foundation
import ScreenCaptureKit

// Monotonic times. A lid transition can temporarily remove a virtual display
// from the active list while WindowServer still owns its vendor/product/serial.
struct DisplayWake {
  private(set) var readyAfter: TimeInterval = 0

  mutating func woke(at now: TimeInterval) {
    readyAfter = now + 0.5
  }

  func canConfigure(at now: TimeInterval, sleeping: Bool) -> Bool {
    !sleeping && now >= readyAfter
  }
}

struct DisplayRecovery {
  private var retries: [TimeInterval] = []
  private var awaitingFrame: TimeInterval?

  // A new stream may start successfully but never emit a usable frame.
  // Only watch startup. A static desktop can be silent indefinitely.
  mutating func starting(at now: TimeInterval) { awaitingFrame = now }
  mutating func receivedFrame() { awaitingFrame = nil }
  func firstFrameOverdue(at now: TimeInterval) -> Bool {
    guard let awaitingFrame else { return false }
    return now - awaitingFrame >= 4
  }

  // Leave room for two in-place restarts before the viewer's 20 s timeout.
  mutating func retry(at now: TimeInterval) -> Bool {
    retries.removeAll { now - $0 >= 20 }
    guard retries.count < 2 else { return false }
    retries.append(now)
    return true
  }
}

extension DisplayRecovery {
  var awaitingFirstFrame: Bool { awaitingFrame != nil }
  enum Action { case pause, retry, ignore }

  static func action(for error: Error, current: Bool) -> Action {
    let failure = error as NSError
    if failure.domain == SCStreamErrorDomain,
      failure.code == SCStreamError.Code.userStopped.rawValue
        || failure.code == SCStreamError.Code.userDeclined.rawValue
    {
      return .pause
    }
    return current ? .retry : .ignore
  }
}
