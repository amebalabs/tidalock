import AppKit
import CryptoKit

// Independent of the video socket so either end can change direction while
// idle. Only the paired key can establish a link. No screen data travels here.
final class DesktopMenu {
  private var listener: Wire?
  private var address = ""
  private var client: Wire?
  private var session: Session?
  private let writes = DispatchQueue(label: "desktop.menu")
  private(set) var pending = false
  private(set) var notice: String?
  var connected: Bool { session != nil }

  func reset() {
    client?.stop()
    client = nil
    session = nil
    listener = nil
    pending = false
    notice = nil
  }

  func poll(_ pair: Pairing?) {
    guard let pair, pair.role == .secondary, let ip = try? bridgeAddress() else {
      if listener != nil { reset() }
      return
    }
    if address != ip {
      reset()
      address = ip
    }
    if listener == nil { listener = try? Wire.connect(ip, listen: true, port: 49380) }
    guard let (wire, _) = listener?.incoming() else { return }
    guard client == nil else { wire.stop(); return }
    client = wire
    DispatchQueue.global(qos: .utility).async {
      defer {
        wire.stop()
        DispatchQueue.main.async {
          if self.client === wire { self.reset() }
        }
      }
      do {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: pair.privateKey)
        let link = try Session(wire, identity: key, peer: pair.remoteKey, host: true, menu: true)
        DispatchQueue.main.async {
          if self.client === wire { self.session = link }
        }
        while true {
          let reply = try link.receive(limit: 1)
          guard reply.count == 1, let status = reply.first, status <= 2 else { return }
          DispatchQueue.main.async {
            guard self.session === link else { return }
            self.pending = false
            self.notice = [nil, "Request declined on Omarchy", "Couldn’t switch desktops"][Int(status)]
          }
        }
      } catch { return }
    }
  }

  func send(_ action: UInt8) {
    guard let session, !pending else { return }
    pending = true
    notice = nil
    writes.async {
      do { try session.send(Data([action])) } catch { session.wire.stop() }
    }
  }
}

extension Controller {
  func desktopItems(_ menu: NSMenu) {
    let link = desktopMenu
    let mode: Int
    if let control = active?.reverseControl { mode = control ? 3 : 4 }
    else if let host { mode = host.session.nativeDisplay ? 1 : 2 }
    else { mode = 0 }
    let status: String
    if recovery.paused { status = "Sharing paused" }
    else if configuring && mode == 0 { status = "Mac sharing needs permission" }
    else if link.pending { status = "Waiting for Omarchy…" }
    else if let notice = link.notice { status = notice }
    else if waiting { status = "Connecting…" }
    else if mode == 0 { status = link.connected ? "Connected · Thunderbolt" : "Waiting for Omarchy…" }
    else { status = ["", "Sharing built-in display", "Sharing virtual 5K", "Viewing Omarchy · Control", "Viewing Omarchy · View only"][mode] }

    func item(_ title: String, _ symbol: String, _ action: Selector?) -> NSMenuItem {
      let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      entry.target = self
      entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
      return entry
    }
    _ = item(status, mode == 0 ? "bolt" : "bolt.fill", nil)
    if let viewer {
      _ = item("Show Omarchy", "macwindow", #selector(showApp))
      _ = item(viewer.win.styleMask.contains(.fullScreen) ? "Exit Full Screen" : "Enter Full Screen",
               "arrow.up.left.and.arrow.down.right", #selector(desktopFullscreen))
    }
    if !recovery.paused {
      let choices = [
        ("Disconnect", "stop.circle"),
        ("Share Built-in Display", "laptopcomputer"),
        ("Share Virtual 5K Display", "display"),
        ("Control Omarchy", "keyboard"),
        ("View Omarchy", "eye")
      ]
      for i in [1, 2, 3, 4, 0] {
        if i == 1 || i == 3 || i == 0 { menu.addItem(.separator()) }
        let localCapture = i == 1 || i == 2
        let enabled = link.connected && !link.pending && (i == 0 || i != mode)
          && (!localCapture || !configuring)
        let entry = item(choices[i].0, choices[i].1, enabled ? #selector(desktopAction(_:)) : nil)
        entry.tag = i
        if i != 0 && i == mode { entry.state = .on }
      }
    }
    menu.addItem(.separator())
  }
  @objc func togglePassthrough() {
    guard let viewer, viewer.supportsPassthrough else { return }
    UserDefaults.standard.omarchyPassthrough.toggle()
    viewer.updateShortcuts()
    settings?.refresh()
  }
  @objc func toggleKeyboardRelease() { viewer?.toggleKeyboardRelease() }
  @objc func setupKarabiner() {
    viewer?.resignControl()
    defer { viewer?.updateShortcuts() }
    do {
      try Karabiner.installRule()
      let alert = NSAlert()
      alert.messageText = "Put Tidalock first in Complex Modifications"
      alert.informativeText = """
        In Karabiner-Elements 16 or later, open Complex Modifications → Add predefined rule. \
        Enable “Tidalock: keyboard passthrough to Omarchy” and drag it to the top of your profile.

        Simple Modifications still apply. The rule reserves F20 for Caps Lock while passthrough is active.
        """
      alert.addButton(withTitle: "Open Karabiner-Elements")
      alert.addButton(withTitle: "Later")
      if alert.runModal() == .alertFirstButtonReturn {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Karabiner-Elements.app"))
      }
    } catch { NSAlert(error: error).runModal() }
  }
  @objc func desktopAction(_ sender: NSMenuItem) {
    guard (0...4).contains(sender.tag) else { return }
    desktopMenu.send(UInt8(sender.tag))
  }
  @objc func desktopFullscreen() {
    showApp()
    viewer?.win.toggleFullScreen(nil)
  }
}
