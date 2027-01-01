import Darwin
import Foundation

// Lock only the logged-in session that started sending frames. A failed
// connection attempt or an inactive Fast User Switching session must never
// lock the person currently using the console.
enum DisconnectLock {
  static let key = "lockSharedMacOnDisconnect"

  static func shouldLock(enabled: Bool, delivered: Bool, active: Bool, ownsConsole: Bool) -> Bool {
    enabled && delivered && active && ownsConsole
  }

  // There is no public AppKit lock request. Resolve the login framework's
  // optional entry point at runtime, never inject a shortcut or treat display
  // sleep as a lock. Keep the library loaded for the life of the process.
  private static let request: (@convention(c) () -> Void)? = {
    guard let framework = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
                                 RTLD_LAZY | RTLD_LOCAL),
          let symbol = dlsym(framework, "SACLockScreenImmediate") else { return nil }
    return unsafeBitCast(symbol, to: (@convention(c) () -> Void).self)
  }()

  static var available: Bool { request != nil }
  static func finish(delivered: Bool, active: Bool) {
    guard UserDefaults.standard.bool(forKey: key) else { return }
    var console = stat()
    let ownsConsole = stat("/dev/console", &console) == 0 && console.st_uid == getuid()
    if shouldLock(enabled: true, delivered: delivered, active: active, ownsConsole: ownsConsole) {
      request?()
    }
  }
}
