import AppKit

func testDockIcon() {
  func window(_ style: NSWindow.StyleMask) -> NSWindow {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: style, backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    return window
  }
  let main = window([.titled, .closable])
  let status = window(.borderless)
  precondition(DockIcon.policy(for: [], hidden: false) == .accessory)
  precondition(DockIcon.policy(for: [main, status], hidden: false) == .accessory)
  status.orderFrontRegardless()
  precondition(DockIcon.policy(for: [main, status], hidden: false) == .accessory)
  main.orderFrontRegardless()
  precondition(DockIcon.policy(for: [main, status], hidden: false) == .regular)
  main.close()
  precondition(DockIcon.policy(for: [main, status], hidden: false) == .accessory)
  precondition(DockIcon.policy(for: [main, status], hidden: true) == .regular)
  status.close()
  print("PASS Dock icon follows open windows and ignores the status item")
}
