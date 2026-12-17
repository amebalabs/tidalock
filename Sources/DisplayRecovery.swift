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
  // A static desktop can also be silent indefinitely after the first frame.
  mutating func starting(at now: TimeInterval) { awaitingFrame = now }
  // Blank/suspended may be the last callback. Repeated notifications must
  // not push out the deadline, including during initial stream startup.
  mutating func interrupted(at now: TimeInterval) {
    if awaitingFrame == nil { awaitingFrame = now }
  }
  mutating func receivedFrame() { awaitingFrame = nil }
  func frameOverdue(at now: TimeInterval) -> Bool {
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

// AppKit sends a burst of notifications for a single display change, including
// changes made by this app. Inspect the settled layout once, never per frame.
struct DisplayLayout {
  private var screens: Set<CGDirectDisplayID>?
  private var deadline: TimeInterval?

  mutating func changed(at now: TimeInterval) {
    deadline = now + 0.5
  }

  mutating func needsCheck(at now: TimeInterval) -> Bool {
    guard let deadline, now >= deadline else { return false }
    self.deadline = nil
    return true
  }

  func topologyChanged(_ current: Set<CGDirectDisplayID>) -> Bool {
    guard let screens else { return false }
    return screens != current
  }

  mutating func record(_ current: Set<CGDirectDisplayID>) {
    screens = current
  }

  static func active() -> Set<CGDirectDisplayID>? {
    MainDisplay.activeDisplays().map { Set($0) }
  }
}
