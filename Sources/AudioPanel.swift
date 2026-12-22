import AppKit
import AVFoundation

extension Controller {
  @objc func useMicrophoneAsDefault() {
    guard case .receiving = microphone.status, !microphone.useMicrophoneAsDefault() else { return }
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Couldn’t change the default input"
    alert.informativeText = "Select Tidalock Microphone in System Settings → Sound → Input."
    alert.runModal()
  }

  @objc func showMicrophoneDriver() {
    guard let folder = Bundle.main.builtInPlugInsURL else { return }
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Set Up Tidalock Microphone"
    alert.informativeText =
      "Copy TidalockMicrophone.driver into /Library/Audio/Plug-Ins/HAL in Finder. Approve the copy as an administrator, then restart this Mac and enable Use Remote Microphone."
    alert.addButton(withTitle: "Show Both Folders")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    NSWorkspace.shared.open(URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL"))
    NSWorkspace.shared.activateFileViewerSelecting([folder.appendingPathComponent("TidalockMicrophone.driver")])
  }

  var canConfigureAudio: Bool {
    role != nil && pairing != nil && !blocked && !choosing && !desktopMenu.connected
      && request?.info.adaptive != true && active?.reverseControl == nil && active?.nativeDisplay != true
  }

  var audioHeading: String? {
    guard active != nil, !waiting, let peer = request?.info.name else { return nil }
    if hiddenViewer { return "Connected to \(peer)" }
    return role == .main ? "Viewing \(peer)" : "Sharing with \(peer)"
  }

  @objc func showAudioPanel() {
    guard canConfigureAudio, let role else { return }
    if audioPanel == nil { audioPanel = AudioPanel(self, role: role) }
    audioPanel?.show()
  }

  @objc func toggleViewerMic() {
    guard canConfigureAudio, role == .main, viewer != nil, !hiddenViewer else { return }
    setAudio(Microphone.send, enabled: !microphone.advertise(.main))
  }

  @objc func stopSendingMicrophone() {
    setAudio(Microphone.send, enabled: false)
  }

  func setAudio(_ key: String, enabled: Bool) {
    if key == Microphone.send || key == Microphone.receive {
      microphone.stop(resetRoute: true)
    } else {
      audio.stop()
    }
    if key == Microphone.send && enabled && AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      let peer = pairing?.remoteKey
      AVCaptureDevice.requestAccess(for: .audio) { allowed in
        DispatchQueue.main.async {
          guard self.pairing?.remoteKey == peer, self.role == .main else { return }
          if allowed {
            UserDefaults.standard.set(true, forKey: Microphone.send)
          } else {
            UserDefaults.standard.removeObject(forKey: Microphone.send)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Microphone Access Required"
            alert.informativeText =
              "Allow Tidalock in System Settings → Privacy & Security → Microphone, then turn on Send Microphone."
            alert.runModal()
          }
          self.updateAudioControls()
        }
      }
    } else {
      UserDefaults.standard.set(enabled, forKey: key)
    }
    updateAudioControls()
  }

  func updateAudioControls() {
    if let audioPanel {
      if canConfigureAudio { audioPanel.refresh() } else { audioPanel.panel.close() }
    }
    viewer?.updateAudioButtons(self)
    updateStatusButton()
  }
}

// Keep the window local even when the viewer forwards all keystrokes to the other Mac.
final class AudioPanel: NSObject, NSWindowDelegate, NSMenuDelegate {
  private unowned let app: Controller
  let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
  private let role: Role
  private let heading = NSTextField(labelWithString: "")
  private let sound = NSTextField(wrappingLabelWithString: "")
  private let mic = NSTextField(wrappingLabelWithString: "")
  private let input = NSPopUpButton(frame: .zero, pullsDown: false)
  private let restore = NSButton(title: "Use Tidalock Microphone as Default", target: nil, action: nil)
  private var options = [String: NSButton]()
  private var devices: AVCaptureDevice.DiscoverySession?
  private var choosingInput = false
  private var lastInputs = [Microphone.InputChoice]()

  init(_ app: Controller, role: Role) {
    self.app = app
    self.role = role
    super.init()
    panel.title = "Audio Settings"
    panel.isReleasedWhenClosed = false
    panel.isRestorable = false
    panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    panel.delegate = self
    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 9
    stack.translatesAutoresizingMaskIntoConstraints = false
    func add(_ view: NSView) {
      stack.addArrangedSubview(view)
      view.widthAnchor.constraint(equalToConstant: 380).isActive = true
    }
    func option(_ title: String, _ key: String) {
      let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggle(_:)))
      options[key] = button
      add(button)
    }
    heading.font = .systemFont(ofSize: 14, weight: .semibold)
    heading.lineBreakMode = .byTruncatingTail
    add(heading)
    stack.setCustomSpacing(16, after: heading)
    if role == .main {
      option("Send Microphone", Microphone.send)
      devices = Microphone.discovery()
      input.autoenablesItems = false
      input.menu?.delegate = self
      input.target = self
      input.action = #selector(selectInput)
      input.setAccessibilityLabel("Microphone Input")
      let label = NSTextField(labelWithString: "Input")
      label.setContentHuggingPriority(.required, for: .horizontal)
      input.setContentHuggingPriority(.defaultLow, for: .horizontal)
      input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
      let row = NSStackView(views: [label, input])
      row.distribution = .fill
      add(row)
    } else if Microphone.installed {
      option("Use Remote Microphone", Microphone.receive)
      restore.target = app
      restore.action = #selector(Controller.useMicrophoneAsDefault)
      stack.addArrangedSubview(restore)
    } else {
      stack.addArrangedSubview(NSButton(title: "Set Up Tidalock Microphone…", target: app,
                                        action: #selector(Controller.showMicrophoneDriver)))
    }
    for field in [mic, sound] {
      field.font = .systemFont(ofSize: 12)
      field.textColor = .secondaryLabelColor
      field.preferredMaxLayoutWidth = 380
    }
    add(mic)
    let divider = NSBox()
    divider.boxType = .separator
    add(divider)
    if role == .main {
      option("Play Remote Audio", AudioLink.play)
    } else if #available(macOS 14.2, *) {
      option("Share System Audio", AudioLink.share)
      option("Mute This Mac While Streaming", AudioLink.mute)
    }
    add(sound)
    let content = panel.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
      stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
    ])
  }

  func windowWillClose(_ note: Notification) { app.audioPanel = nil }

  func show() {
    refresh()
    NSApp.activate(ignoringOtherApps: true)
    if !panel.isVisible {
      panel.setContentSize(panel.contentView!.fittingSize)
      if let screen = app.viewer?.win.screen ?? NSScreen.main {
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
      }
    }
    panel.makeKeyAndOrderFront(nil)
  }

  @objc private func toggle(_ sender: NSButton) {
    guard app.canConfigureAudio, let key = options.first(where: { $0.value === sender })?.key else { return }
    app.setAudio(key, enabled: sender.state == .on)
  }

  @objc private func selectInput() {
    guard app.canConfigureAudio, let item = input.selectedItem, item.isEnabled else { return }
    let uid = item.representedObject as? String
    guard uid != UserDefaults.standard.string(forKey: Microphone.selection) else { return }
    app.microphone.stop()
    UserDefaults.standard.set(uid, forKey: Microphone.selection)
    refresh()
  }

  // Don't replace menu items during tracking if a USB device disappears.
  func menuWillOpen(_ menu: NSMenu) { choosingInput = true }
  func menuDidClose(_ menu: NSMenu) { choosingInput = false }

  private func refreshInputs() {
    guard let devices, !choosingInput else { return }
    let selected = UserDefaults.standard.string(forKey: Microphone.selection)
    let choices = Microphone.InputChoice.choices(
      devices.devices.map { .init(uid: $0.uniqueID, name: $0.localizedName) },
      system: Microphone.defaultInputUID, selected: selected)
    guard choices != lastInputs || input.selectedItem?.representedObject as? String != selected else { return }
    lastInputs = choices
    input.removeAllItems()
    for choice in choices {
      // NSPopUpButton.addItem(withTitle:) drops duplicate device names.
      let item = NSMenuItem(title: choice.name, action: nil, keyEquivalent: "")
      item.representedObject = choice.uid
      item.isEnabled = choice.available
      input.menu?.addItem(item)
      if choice.uid == selected { input.select(item) }
    }
  }

  func refresh() {
    let main = role == .main
    let peer = app.request?.info.name ?? "your paired Mac"
    let title = app.audioHeading ?? (main ? "Viewing Mac" : "Shared Mac")
    if heading.stringValue != title { heading.stringValue = title }
    for (key, button) in options {
      let enabled = key == Microphone.send ? app.microphone.advertise(.main)
        : UserDefaults.standard.bool(forKey: key)
      if (button.state == .on) != enabled { button.state = enabled ? .on : .off }
    }
    refreshInputs()
    let soundText: String
    if case .message(let text) = app.audio.status {
      soundText = text
    } else {
      soundText = main ? "Plays through this Mac’s default output."
        : options[AudioLink.share] == nil ? "Sharing system audio requires macOS 14.2."
        : "Shares app sounds and notifications with the viewing Mac."
    }
    if sound.stringValue != soundText { sound.stringValue = soundText }
    var canRestore = false
    let micText: String
    switch app.microphone.status {
    case .sending(let name):
      micText = "Sending \(name) to \(peer). Close the desktop to pause."
    case .receiving:
      let current = Microphone.defaultInputUID
      canRestore = current != nil && current != Microphone.inputUID
      micText = current == Microphone.inputUID ? "Receiving · Tidalock Microphone is the default input."
        : current == nil ? "Receiving · Default input unavailable." : "Receiving · Another input is selected."
    case .message(let text):
      micText = lastInputs.last?.available == false ? "Selected microphone disconnected." : text
    case nil:
      if main && app.microphone.advertise(.main) {
        micText = app.recovery.paused ? "Microphone paused."
          : app.microphoneSuspended ? "Reopen the desktop to resume sending." : "Waiting for a desktop connection."
      } else {
        micText = main ? "Send this input to \(peer). Switching apps keeps it on."
          : "Tidalock selects the virtual input when audio arrives and restores your previous input when it stops."
      }
    }
    if mic.stringValue != micText { mic.stringValue = micText }
    if restore.isHidden == canRestore { restore.isHidden = !canRestore }
  }
}
