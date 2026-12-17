import Foundation
import ScreenCaptureKit

func testDisplayRecovery() throws {
  for code in [SCStreamError.Code.userStopped, .userDeclined] {
    let error = NSError(domain: SCStreamErrorDomain, code: code.rawValue)
    for current in [false, true] {
      precondition(DisplayRecovery.action(for: error, current: current) == .pause)
    }
    let other = NSError(domain: "unrelated", code: code.rawValue)
    precondition(DisplayRecovery.action(for: other, current: false) == .ignore)
    precondition(DisplayRecovery.action(for: other, current: true) == .retry)
  }
  var wake = DisplayWake()
  precondition(wake.canConfigure(at: 0, sleeping: false))
  precondition(!wake.canConfigure(at: 90, sleeping: true))
  wake.woke(at: 100)
  precondition(!wake.canConfigure(at: 100.49, sleeping: false))
  precondition(wake.canConfigure(at: 100.5, sleeping: false))
  precondition(!wake.canConfigure(at: 101, sleeping: true))

  var recovery = DisplayRecovery()
  precondition(!recovery.frameOverdue(at: 102))
  recovery.starting(at: 102)
  precondition(!recovery.frameOverdue(at: 105))
  precondition(recovery.frameOverdue(at: 106))
  precondition(recovery.retry(at: 106))
  recovery.starting(at: 107)
  precondition(!recovery.frameOverdue(at: 107))
  precondition(recovery.frameOverdue(at: 111))
  precondition(recovery.retry(at: 111))
  recovery.starting(at: 112)
  recovery.receivedFrame()
  precondition(!recovery.frameOverdue(at: 1000))

  // An explicit interruption arms a new deadline even after good frames.
  recovery.interrupted(at: 1000)
  recovery.interrupted(at: 1003)
  precondition(!recovery.frameOverdue(at: 1003.99))
  precondition(recovery.frameOverdue(at: 1004))
  recovery.receivedFrame()
  precondition(!recovery.frameOverdue(at: 2000))
  recovery.starting(at: 2000)
  recovery.interrupted(at: 2003)
  precondition(recovery.frameOverdue(at: 2004))

  // A stream that keeps stopping after a single good frame still backs off.
  precondition(!recovery.retry(at: 115))
  precondition(recovery.retry(at: 126))
  precondition(!recovery.retry(at: 127))
  precondition(recovery.retry(at: 131))
  print("PASS virtual display wake settling, interrupted capture, bounded retries and idle desktops")
}
