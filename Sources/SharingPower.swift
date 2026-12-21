import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import OSLog
import notify

// Main thread only. An idle host needs the CPU for discovery, but only an
// approved virtual desktop needs WindowServer to wake and render frames.
final class SharingPower {
  static let key = "keepAwakeOnAC"
  enum Mode {
    case off, listening, displaying

    func needsDisplayWake(from previous: Mode, afterSystemWake: Bool) -> Bool {
      self == .displaying && (previous != self || afterSystemWake)
    }
  }

  private var mode = Mode.off
  private var activity: NSObjectProtocol?
  private var wakeID: IOPMAssertionID = 0

  private var powerToken: Int32 = -1
  private(set) var onAC = false

  init() {
    // Only the active source matters, not changes to the battery estimate.
    let status = notify_register_dispatch(kIOPSNotifyPowerSource, &powerToken, .main) { [weak self] _ in
      self?.refreshPowerSource()
    }
    guard status == NOTIFY_STATUS_OK else {
      powerToken = -1
      Logger().error("Unable to monitor external power. Keep Awake is unavailable.")
      return
    }
    refreshPowerSource()
  }

  func refreshPowerSource() {
    if powerToken != -1, let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() {
      let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue()
      onAC = source as String? == kIOPMACPowerKey
    } else {
      onAC = false
    }
    if !onAC { set(.off) }
  }

  static func desiredMode(virtualHost: Bool, viewerAway: Bool, onAC: Bool) -> Mode {
    guard onAC else { return .off }
    return virtualHost && !viewerAway ? .displaying : .listening
  }

  func set(_ next: Mode, afterSystemWake: Bool = false) {
    let wake = next.needsDisplayWake(from: mode, afterSystemWake: afterSystemWake)
    if next != mode {
      mode = next
      let process = ProcessInfo.processInfo
      let previous = activity
      var options: ProcessInfo.ActivityOptions = .idleSystemSleepDisabled
      if next == .displaying { options.insert(.idleDisplaySleepDisabled) }
      activity = next == .off ? nil
        : process.beginActivity(options: options, reason: "Tidalock on external power")
      if let previous { process.endActivity(previous) }
      releaseWake()
    }
    guard wake else { return }

    // Preventing idle sleep cannot turn on a display that's already asleep.
    // Request a wake once, then let the real screen wake notification gate capture.
    var id = wakeID
    let result = IOPMAssertionDeclareUserActivity(
      "Tidalock remote desktop" as CFString, kIOPMUserActiveRemote, &id)
    if result == kIOReturnSuccess {
      wakeID = id
    } else {
      releaseWake()
      Logger().error("Remote display wake request failed: \(result, privacy: .public)")
    }
  }

  private func releaseWake() {
    guard wakeID != 0 else { return }
    IOPMAssertionRelease(wakeID)
    wakeID = 0
  }

  deinit {
    if powerToken != -1 { notify_cancel(powerToken) }
    set(.off)
  }
}
