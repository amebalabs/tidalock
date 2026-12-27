import AppKit

// Stay in the menu bar alone until there is a window to switch to.
enum DockIcon {
  static func policy(for windows: [NSWindow], hidden: Bool) -> NSApplication.ActivationPolicy {
    // The status item has its own window, without a title bar. Minimized and
    // hidden windows still need the Dock to bring them back.
    let open = windows.contains {
      $0.styleMask.contains(.titled) && ($0.isVisible || $0.isMiniaturized)
    }
    return open || hidden ? .regular : .accessory
  }

  static func update(_ app: NSApplication) {
    let policy = policy(for: app.windows, hidden: app.isHidden)
    guard app.activationPolicy() != policy else { return }
    app.setActivationPolicy(policy)
  }

  // macOS won't bring an app without a Dock icon to the front. Call this
  // before showing a window that someone asked for.
  static func activate(_ app: NSApplication) {
    if app.activationPolicy() != .regular { app.setActivationPolicy(.regular) }
    app.activate(ignoringOtherApps: true)
  }
}
