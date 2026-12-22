import AppKit
import CryptoKit
import OSLog
import ServiceManagement

extension NSMenu {
  func submenu(_ title: String) -> NSMenu {
    let child = NSMenu(title: title)
    addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
    return child
  }

  @discardableResult
  func command(_ title: String, _ target: AnyObject, _ action: Selector, key: String = "") -> NSMenuItem {
    let item = addItem(withTitle: title, action: action, keyEquivalent: key)
    item.target = target
    return item
  }
}

extension Controller: NSMenuDelegate, NSMenuItemValidation {
  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(showAudioPanel): return canConfigureAudio
    case #selector(showScalePanel): return canScale
    case #selector(choose): return idle && !blocked
    case #selector(forget): return pairing != nil
    case #selector(remoteDesktopAction(_:)): return viewer?.canSendDesktopAction == true
    default: return true
    }
  }

  func installMenu() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.image = NSImage(
      systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Tidalock")
    item.button?.toolTip = "Tidalock"
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    statusItem = item
  }
  func updateStatusButton() {
    guard let button = statusItem?.button else { return }
    let title: String
    let label: String
    if case .sending = microphone.status {
      title = "  Mic On"
      label = "Tidalock · Sending microphone to \(request?.info.name ?? "remote Mac")"
    } else {
      title = active?.reverseControl != nil && viewer != nil ? "  Omarchy" : host != nil ? "  Sharing" : ""
      label = host != nil ? "Tidalock · Sharing screen" : "Tidalock"
    }
    guard button.title != title || button.toolTip != label else { return }
    button.title = title
    button.toolTip = label
    button.setAccessibilityLabel(label)
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    if menu === remoteDesktopsMenu {
      if let viewer, viewer.controlsMac { populateRemoteDesktops(menu, viewer: viewer) }
      return
    }
    if pairing?.role == .secondary, desktopMenu.connected { desktopItems(menu) }
    if configuring && viewer != nil { add("Set Up Mac Sharing…", #selector(showSharingSetup)) }
    @discardableResult
    func add(_ title: String, _ selector: Selector) -> NSMenuItem {
      menu.command(title, self, selector)
    }
    if canConfigureAudio, let audioHeading { menu.addItem(.sectionHeader(title: audioHeading)) }
    if viewer == nil || role != .secondary {
      add(viewer == nil ? "Open Tidalock" : "Show Remote Desktop", #selector(showApp))
    }
    if case .sending = microphone.status {
      add("Stop Sending Microphone", #selector(stopSendingMicrophone))
    }
    if pairing != nil {
      add(recovery.paused ? "Resume" : "Pause", #selector(togglePause))
      menu.addItem(.separator())
    }
    if canConfigureAudio { add("Audio Settings…", #selector(showAudioPanel)) }
    if let viewer, viewer.controlsMac {
      populateRemoteDesktops(menu.submenu(remoteDesktopsMenu.title), viewer: viewer)
      if AXIsProcessTrusted() {
        add("Send System Shortcuts to Remote Mac", #selector(toggleSystemShortcuts)).state =
          UserDefaults.standard.forwardSystemShortcuts ? .on : .off
      } else {
        add(accessibilityTitle, #selector(enableSystemShortcuts))
      }
    }
    if let viewer, viewer.supportsPassthrough {
      let enabled = UserDefaults.standard.omarchyPassthrough
      add("Keyboard Passthrough to Omarchy", #selector(togglePassthrough)).state = enabled ? .on : .off
      if enabled && Karabiner.available && !Karabiner.configured {
        add("Set Up Karabiner…", #selector(setupKarabiner))
      }
      if enabled && !AXIsProcessTrusted() {
        add(accessibilityTitle, #selector(enableSystemShortcuts))
      }
    }
    if canScale { add("Virtual Display Settings…", #selector(showScalePanel)) }
    if role == .secondary, pairing != nil, viewer == nil {
      let item = add("Keep Awake on External Power", #selector(toggleKeepAwake))
      item.state = UserDefaults.standard.bool(forKey: SharingPower.key) ? .on : .off
      item.toolTip = "Prevent idle sleep while ready to share. Wake the display for a paired virtual desktop."
    }
    if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
    let status = SMAppService.mainApp.status
    if status == .requiresApproval {
      add("Approve Login Item…", #selector(loginSettings))
    } else {
      add("Open at Login", #selector(toggleLogin)).state = status == .enabled ? .on : .off
    }
    menu.addItem(.separator())
    add("Quit Tidalock", #selector(quit))
  }
  @objc func toggleSystemShortcuts() {
    guard let viewer, viewer.controlsMac else { return }
    UserDefaults.standard.forwardSystemShortcuts.toggle()
    viewer.updateShortcuts()
  }
  var accessibilityTitle: String {
    permissionAttempt == .input ? "Open Accessibility Settings…" : "Allow Accessibility on This Mac…"
  }

  @objc func enableSystemShortcuts() {
    guard let viewer, viewer.controlsMac || viewer.supportsPassthrough else { return }
    requestAccess(.input)
  }
  @objc func showSharingSetup() {
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }
  @objc func quit() { NSApp.terminate(nil) }
  @objc func showApp() {
    NSApp.activate(ignoringOtherApps: true)
    _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
  }
  @objc func loginSettings() { SMAppService.openSystemSettingsLoginItems() }
  func registerLogin() {
    // Login is opt-in.
    UserDefaults.standard.register(defaults: ["loginOptOut": true])
    guard role != nil, !UserDefaults.standard.bool(forKey: "loginOptOut") else { return }
    let app = SMAppService.mainApp
    if app.status == .notRegistered || app.status == .notFound {
      do { try app.register() } catch {
        Logger().error(
          "Login registration failed with code \((error as NSError).code,privacy:.public)")
      }
    }
    Logger().notice("Login item status \(app.status.rawValue,privacy:.public)")
  }
  @objc func toggleLogin() {
    let app = SMAppService.mainApp
    do {
      if app.status == .enabled {
        try app.unregister()
        UserDefaults.standard.set(true, forKey: "loginOptOut")
      } else {
        UserDefaults.standard.set(false, forKey: "loginOptOut")
        try app.register()
        if app.status == .requiresApproval { loginSettings() }
      }
    } catch { loginSettings() }
  }
  @objc func toggleKeepAwake() {
    let defaults = UserDefaults.standard
    defaults.set(!defaults.bool(forKey: SharingPower.key), forKey: SharingPower.key)
    updateSharingPower()
  }
  @objc func togglePause() {
    setPaused(!recovery.paused)
    if !idle { end(nil) } else { home() }
  }
  func setPaused(_ paused: Bool) {
    recovery.paused = paused
    if paused {
      sharingPower = nil
      discardReconnectState()
    }
    UserDefaults.standard.set(paused, forKey: "paused")
    if !paused { recovery.connected() }
  }
  func restorePairing() {
    do {
      pairing = try store.load()
      if let pairing {
        discovery.identity = try Curve25519.KeyAgreement.PrivateKey(
          rawRepresentation: pairing.privateKey)
        role = pairing.role
        viewOnly = !pairing.control
        recovery.paused = UserDefaults.standard.bool(forKey: "paused")
      }
      blocked = false
    } catch { keychainError() }
  }
  func keychainError() {
    blocked = true
    discovery.reset()
    heading(
      "Unlock your pairing",
      "Tidalock couldn’t access its key in the login Keychain. Unlock it, then try again."
    )
    row([button("Try Again", #selector(retryKey), primary: true)])
    window.makeKeyAndOrderFront(nil)
  }
  @objc func retryKey() {
    restorePairing()
    if !blocked {
      registerLogin()
      home()
    }
  }
  func savePair(_ peer: Peer, control: Bool) -> Bool {
    guard let role else { return false }
    if let pairing {
      return pairing.matches(peer.info.key, role: role) && pairing.control == control
    }
    let value = Pairing(
      role: role, privateKey: discovery.identity.rawRepresentation, remoteKey: peer.info.key,
      control: control)
    do {
      try store.save(value)
      pairing = value
      return true
    } catch {
      end(nil)
      keychainError()
      return false
    }
  }
  @objc func forget() {
    guard pairing != nil else { return }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "Forget this computer?"
    a.informativeText =
      "Sharing will stop. Forget the pairing on both computers before setting up again."
    a.addButton(withTitle: "Cancel")
    a.addButton(withTitle: "Forget Computer")
    guard a.runModal() == .alertSecondButtonReturn else { return }
    setPaused(true)
    if !idle { end(nil) }
    do { try store.remove() } catch {
      keychainError()
      return
    }
    for key in [AudioLink.share, AudioLink.play, AudioLink.mute, SharingPower.key,
                Microphone.send, Microphone.receive, Microphone.selection] {
      UserDefaults.standard.removeObject(forKey: key)
    }
    for binding in DesktopBinding.allCases {
      UserDefaults.standard.removeObject(forKey: binding.rawValue)
    }
    desktopMenu.reset()
    audioPanel?.panel.close()
    pairing = nil
    discovery.reset()
    discovery.identity = Curve25519.KeyAgreement.PrivateKey()
    recovery = Recovery()
    setPaused(false)
    home()
  }
}
