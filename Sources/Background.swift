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
    case #selector(copyRemoteScreenshot): return screenshotSource != nil
    case #selector(showInspector): return !waiting && (viewer != nil || host != nil)
    case #selector(choose): return idle && !blocked
    case #selector(forget): return pairing != nil
    case #selector(remoteDesktopAction(_:)): return viewer?.canSendDesktopAction == true
    default: return true
    }
  }

  private var screenshotSource: Presenter? {
    guard !copyingScreenshot, !waiting, !sleeping, !sessionInactive, !hiddenViewer,
      let viewer, viewer.win.isVisible, !viewer.win.isMiniaturized,
      let presenter = viewer.surface.presenter, presenter.hasFrame else { return nil }
    return presenter
  }

  @objc func copyRemoteScreenshot() {
    guard let presenter = screenshotSource else { return }
    copyingScreenshot = true
    let count = NSPasteboard.general.changeCount
    DispatchQueue.global(qos: .userInitiated).async {
      let png = presenter.screenshot().flatMap(ClipboardImage.png)
      DispatchQueue.main.async {
        self.copyingScreenshot = false
        guard self.screenshotSource === presenter, let surface = self.viewer?.surface else { return }
        guard let png, ClipboardImage.copy(png, to: .general, replacing: count) else {
          surface.showScreenshot("Screenshot not copied")
          return
        }
        let tooLarge = self.clipboard.images && png.count > ClipboardImage.limit
        surface.showScreenshot(tooLarge ? "Screenshot copied locally · Too large to share" : "Screenshot copied")
        self.clipboard.sendChanges()
      }
    }
  }

  func installMenu() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    statusItem = item
    updateStatusButton()
  }
  func updateStatusButton() {
    guard let button = statusItem?.button else { return }
    var state = StatusIcon.State()
    // Viewing works without permission to share this Mac.
    state.attention = blocked || (configuring && idle)
    if case .sending = microphone.status { state.microphone = true }
    state.transferring = files.busy
    state.sharing = host != nil
    state.keyboardReleased = viewer?.surface.keyboardReleased == true
    state.viewer = viewer.map { $0.surface.canControl }
    state.connecting = waiting || reconnectWindow != nil
    state.paused = recovery.paused
    let icon = StatusIcon(state)
    let label = icon.label(request?.info.name)
    // Every state has its own label.
    guard button.toolTip != label else { return }
    button.image = NSImage(systemSymbolName: icon.symbol, accessibilityDescription: label)
    button.appearsDisabled = icon == .connecting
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
    if viewer != nil { add("Copy Remote Screenshot", #selector(copyRemoteScreenshot)) }
    if !waiting, viewer != nil || host != nil { add("Connection Inspector", #selector(showInspector)) }
    if clipboard.enabled, pairing != nil {
      add(clipboard.paused ? "Resume Text & Image Sharing" : "Pause Text & Image Sharing",
          #selector(toggleClipboardPause))
    }
    fileItems(menu)
    if pairing != nil {
      add(recovery.paused ? "Resume" : "Pause", #selector(togglePause))
      menu.addItem(.separator())
    }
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
      if viewer.surface.passthrough || viewer.surface.keyboardReleased {
        let title = viewer.surface.keyboardReleased ? "Resume Keyboard Passthrough" : "Release Keyboard to This Mac"
        let item = add(title, #selector(toggleKeyboardRelease))
        item.keyEquivalent = "\u{1b}"
        item.keyEquivalentModifierMask = [.control, .option]
      }
      if enabled && !AXIsProcessTrusted() {
        add(accessibilityTitle, #selector(enableSystemShortcuts))
      }
    }
    if role == .secondary, pairing != nil, viewer == nil {
      let lock = add("Lock This Mac on Disconnect", #selector(toggleDisconnectLock))
      lock.state = UserDefaults.standard.bool(forKey: DisconnectLock.key) ? .on : .off
      lock.isEnabled = DisconnectLock.available || lock.state == .on
      lock.toolTip = DisconnectLock.available ? "Lock this Mac when a shared desktop session ends, including Pause and Quit."
        : "Screen locking isn’t available on this macOS version."
      let item = add("Keep Awake on External Power", #selector(toggleKeepAwake))
      item.state = UserDefaults.standard.bool(forKey: SharingPower.key) ? .on : .off
      item.toolTip = "Prevent idle sleep while ready to share. Wake the display for a paired virtual desktop."
    }
    if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
    add("Settings…", #selector(showSettings))
    menu.addItem(.separator())
    add("Quit Tidalock", #selector(quit))
  }
  @objc func toggleDisconnectLock() {
    guard role == .secondary, pairing != nil, viewer == nil else { return }
    let enabled = UserDefaults.standard.bool(forKey: DisconnectLock.key)
    guard enabled || DisconnectLock.available else { return }
    UserDefaults.standard.set(!enabled, forKey: DisconnectLock.key)
  }

  @objc func toggleClipboardPause() {
    clipboard.paused.toggle()
    settings?.refresh()
  }

  @objc func toggleSystemShortcuts() {
    guard let viewer, viewer.controlsMac else { return }
    UserDefaults.standard.forwardSystemShortcuts.toggle()
    viewer.updateShortcuts()
    settings?.refresh()
  }
  var accessibilityTitle: String {
    permissionAttempt == .input ? "Open Accessibility Settings…" : "Allow Accessibility on This Mac…"
  }

  @objc func enableSystemShortcuts() {
    guard let viewer, viewer.controlsMac || viewer.supportsPassthrough else { return }
    requestAccess(.input)
  }
  @objc func showSharingSetup() {
    DockIcon.activate(NSApp)
    window.makeKeyAndOrderFront(nil)
  }
  @objc func quit() { NSApp.terminate(nil) }
  @objc func showApp() {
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
    settings?.refresh()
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
    DockIcon.activate(NSApp)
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
                Microphone.send, Microphone.receive, Microphone.selection,
                ClipboardSync.preference, ClipboardSync.imagesPreference, FilesLink.preference,
                FilesLink.copyPreference, FilesLink.dropPreference, DisconnectLock.key] {
      UserDefaults.standard.removeObject(forKey: key)
    }
    for binding in DesktopBinding.allCases {
      UserDefaults.standard.removeObject(forKey: binding.rawValue)
    }
    desktopMenu.reset()
    pairing = nil
    clipboard.paused = false
    discovery.reset()
    discovery.identity = Curve25519.KeyAgreement.PrivateKey()
    recovery = Recovery()
    setPaused(false)
    home()
  }
}
