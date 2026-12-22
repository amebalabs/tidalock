import AppKit
import AVFoundation
import OSLog

// Only the current, approved Mac display session may start an audio channel.
// Use a dedicated serial worker so a slow output device cannot block video.
final class AudioLink {
  static let share = "shareSystemAudio"
  static let play = "playRemoteAudio"
  static let mute = "muteSharedMac"
  private let channel: AudioChannel
  private var route = MicrophoneRoute()

  init(_ channel: AudioChannel) {
    self.channel = channel
    restoreInput()
  }

  private func enabled(_ role: Role) -> Bool {
    let key = channel == .microphone
      ? (role == .secondary ? Microphone.receive : Microphone.send)
      : (role == .secondary ? Self.share : Self.play)
    return UserDefaults.standard.bool(forKey: key)
  }

  private func setupProblem(_ role: Role) -> String? {
    guard channel == .microphone else { return nil }
    if role == .secondary {
      return Microphone.installed ? nil : "Install Tidalock Microphone and restart"
    }
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: return nil
    case .notDetermined: return "Turn on Send Microphone to request access"
    default: return "Allow Microphone in Privacy & Security"
    }
  }

  func advertise(_ role: Role) -> Bool {
    enabled(role) && setupProblem(role) == nil
  }

  private let worker = DispatchQueue(label: "audio.link", qos: .userInitiated)
  private var listener: Wire?
  private var connection: Connection?
  private var retryAfter: TimeInterval = 0
  enum Status {
    case message(String), sending(String), receiving
  }
  private(set) var status: Status?

  // An outgoing connect can finish after the user has stopped sharing.
  private final class Connection {
    private let lock = NSLock()
    private var wire: Wire?
    private var cancelled = false
    func attach(_ wire: Wire) throws {
      lock.lock()
      defer { lock.unlock() }
      guard !cancelled else { throw Fault.closed }
      self.wire = wire
    }
    func checkActive() throws {
      lock.lock()
      defer { lock.unlock() }
      if cancelled { throw Fault.closed }
    }
    func stop() {
      lock.lock()
      defer { lock.unlock() }
      cancelled = true
      wire?.stop()
    }
  }

  private func restoreInput() {
    if channel == .microphone {
      route.restore(current: Microphone.defaultInputUID, select: Microphone.select)
    }
  }

  func useMicrophoneAsDefault() -> Bool {
    route.activate(current: Microphone.defaultInputUID, select: Microphone.select, explicit: true)
  }

  func stop(resetRoute: Bool = false) {
    if connection != nil { restoreInput() }
    if resetRoute { route = MicrophoneRoute() }
    listener = nil
    connection?.stop()
    connection = nil
    status = nil
    retryAfter = 0
  }

  func poll(_ app: Controller) {
    let sharing = app.host != nil
    guard let video = app.active, !app.waiting, !app.sleeping, !app.sessionInactive,
      !video.nativeDisplay, video.reverseControl == nil, let pair = app.pairing,
      let peer = app.request, peer.info.key == pair.remoteKey,
      sharing || app.viewer != nil,
      enabled(sharing ? .secondary : .main)
    else { stop(); return }
    guard connection == nil, ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
    // Wait for the first decoded frame, but keep audio across capture restarts.
    if sharing && app.host?.readyForAudio != true { return }
    let channel = self.channel
    let mic = channel == .microphone
    if let problem = setupProblem(sharing ? .secondary : .main) {
      listener = nil
      status = .message(problem)
      return
    }
    guard let current = app.discovery.peer, current.ip == peer.ip,
      current.info.key == pair.remoteKey, (mic ? current.info.microphone : current.info.audio) == true
    else {
      listener = nil
      status = .message(mic ? "Waiting for microphone on the other Mac" : "Waiting for audio on the other Mac")
      return
    }

    var accepted: Wire?
    if sharing {
      if !mic { guard #available(macOS 14.2, *) else { return } }
      if listener == nil, let ip = try? bridgeAddress() {
        listener = try? Wire.connect(ip, listen: true, port: channel.port)
      }
      guard let (wire, ip) = listener?.incoming(), ip == peer.ip else { return }
      accepted = wire
    }
    let incoming = accepted
    let identity = app.discovery.identity
    let mute = UserDefaults.standard.bool(forKey: Self.mute)
    let attempt = Connection()
    connection = attempt
    status = .message(mic ? "Connecting microphone…" : "Connecting audio…")
    worker.async {
      var unsupportedRate = false
      defer {
        attempt.stop()
        DispatchQueue.main.async { [unsupportedRate] in
          guard self.connection === attempt else { return }
          self.restoreInput()
          self.connection = nil
          if unsupportedRate { self.listener = nil }
          self.retryAfter = ProcessInfo.processInfo.systemUptime + (unsupportedRate ? 15 : 1)
          if mic {
            self.status = .message("Microphone interrupted · Retrying…")
            return
          }
          self.status = .message(unsupportedRate
            ? Fault.unsupportedAudioRate.rawValue : "Audio interrupted · Retrying…")
        }
      }
      do {
        // Resolve a missing input locally before opening another channel on the host.
        let sendingMic = mic && !sharing
        let selection = sendingMic ? UserDefaults.standard.string(forKey: Microphone.selection) : nil
        let device = sendingMic ? Microphone.source(selection) : nil
        if sendingMic && device == nil { throw Fault.audioUnavailable }
        let wire = try incoming ?? Wire.connect(peer.ip, listen: false, port: channel.port)
        try attempt.attach(wire)
        let link = try Session(wire, identity: identity, peer: peer.info.key, host: sharing,
                               audioFor: video, channel: channel)
        let inputName = device?.localizedName
        let ready: (PCMFormat) -> Void = { format in
          Logger().notice("Audio connected at \(format.rate, privacy: .public) Hz")
          DispatchQueue.main.async {
            guard self.connection === attempt else { return }
            if let inputName {
              self.status = .sending(inputName)
            } else if mic {
              _ = self.route.activate(current: Microphone.defaultInputUID, select: Microphone.select)
              self.status = .receiving
            } else {
              self.status = .message("Lossless PCM · \(Double(format.rate) / 1000) kHz · Stereo")
            }
          }
        }
        if mic {
          if let device {
            try Self.sendMicrophone(link, device: device, followDefault: selection == nil,
                                    attempt: attempt, ready: ready)
          } else {
            try Self.receiveMicrophone(link, ready: ready)
          }
        } else if sharing {
          if #available(macOS 14.2, *) { try Self.transmit(link, mute: mute, ready: ready) }
        } else {
          try Self.receive(link, ready: ready)
        }
      } catch {
        unsupportedRate = (error as? Fault) == .unsupportedAudioRate
        Logger().info("Audio channel stopped: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  @available(macOS 14.2, *)
  private static func transmit(_ link: Session, mute: Bool, ready: (PCMFormat) -> Void) throws {
    let tap = SystemAudioTap()
    defer { tap.stop() }
    let queue = try tap.prepare(mute: mute)
    try queue.transmit(link, start: tap.start, ready: ready)
  }

  private static func sendMicrophone(_ link: Session, device: AVCaptureDevice, followDefault: Bool,
                                     attempt: Connection, ready: (PCMFormat) -> Void) throws {
    let queue = try PCMQueue(.microphone)
    let capture = MicrophoneCapture(queue)
    defer { capture.stop() }
    try queue.transmit(link, start: {
      try attempt.checkActive()
      try capture.start(device)
    }, ready: ready) {
      try attempt.checkActive()
      guard device.isConnected, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
        !followDefault || Microphone.device(device.uniqueID) == Microphone.defaultInput
      else { throw Fault.audioUnavailable }
    }
  }

  private static func receiveMicrophone(_ link: Session, ready: (PCMFormat) -> Void) throws {
    let format = PCMFormat.microphone
    guard try link.receive(limit: 8, allowIdle: false) == format.header else { throw Fault.invalid }
    let feed = try MicrophoneFeed()
    try link.wire.readTimeout(milliseconds: 5000)
    try link.send(Session.decoded)
    var started = false
    while true {
      let packet = try link.receive(limit: format.bytes, allowIdle: false)
      try feed.queue.enqueue(packet)
      if !started {
        try link.wire.readTimeout(milliseconds: 2000)
        ready(format)
        started = true
      }
      try link.send(Session.decoded)
    }
  }

  private static func receive(_ link: Session, ready: (PCMFormat) -> Void) throws {
    let format = try PCMFormat(header: link.receive(limit: 8, allowIdle: false))
    let playback = try AudioPlayback(format)
    try link.wire.readTimeout(milliseconds: 2000)
    try link.send(Session.decoded)
    ready(format)
    while true {
      let packet = try link.receive(limit: format.bytes, allowIdle: false)
      if !packet.isEmpty { try playback.play(packet) }
      try link.send(Session.decoded)
    }
  }
}

extension Controller {
  func audioMenu(_ parent: NSMenu) {
    guard let role, pairing != nil, !desktopMenu.connected, request?.info.adaptive != true,
      active?.reverseControl == nil,
      active?.nativeDisplay != true else { return }
    let menu = parent.submenu("Audio")
    func option(_ title: String, _ key: String) -> NSMenuItem {
      let item = menu.command(title, self, #selector(toggleAudio(_:)))
      item.representedObject = key
      item.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
      return item
    }
    if role == .secondary {
      if #available(macOS 14.2, *) {
        let share = option("Share System Audio", AudioLink.share)
        share.toolTip = "Share all app sounds on this Mac, including notifications. No microphone."
        option("Mute This Mac While Streaming", AudioLink.mute).toolTip =
          "Silence local playback only while the remote Mac is receiving audio."
      } else {
        menu.addItem(.sectionHeader(title: "Sharing system audio requires macOS 14.2"))
      }
    } else {
      _ = option("Play Remote Audio", AudioLink.play)
      menu.addItem(.sectionHeader(title: "Output · System Default"))
    }
    if case .message(let text) = audio.status { menu.addItem(.sectionHeader(title: text)) }
    menu.addItem(.separator())
    if role == .secondary {
      if Microphone.installed {
        option("Use Remote Microphone", Microphone.receive).toolTip =
          "Use Tidalock Microphone as this Mac’s default input while receiving voice."
      } else {
        menu.command("Set Up Tidalock Microphone…", self, #selector(showMicrophoneDriver))
      }
    } else {
      let send = option("Send Microphone", Microphone.send)
      // Preferences can survive a permission reset. The next click must request access.
      send.state = microphone.advertise(.main) ? .on : .off
      send.toolTip = "Closing the remote desktop pauses the microphone. Reopening it resumes forwarding."
      let inputs = menu.submenu("Microphone Input")
      let selected = UserDefaults.standard.string(forKey: Microphone.selection)
      func add(_ name: String, _ uid: String?) {
        let item = inputs.command(name, self, #selector(chooseMicrophone(_:)))
        item.representedObject = uid
        item.state = uid == selected ? .on : .off
      }
      let devices = Microphone.sources
      let defaultUID = Microphone.defaultInputUID
      let name = devices.first { $0.uniqueID == defaultUID }?.localizedName
      add(name.map { "System Default (\($0))" } ?? "System Default", nil)
      for device in devices { add(device.localizedName, device.uniqueID) }
      if let selected, !devices.contains(where: { $0.uniqueID == selected }) {
        let missing = inputs.addItem(withTitle: "Disconnected Microphone", action: nil, keyEquivalent: "")
        missing.state = .on
        missing.isEnabled = false
        menu.addItem(.sectionHeader(title: "Selected microphone disconnected"))
      }
    }
    switch microphone.status {
    case .sending(let name):
      menu.addItem(.sectionHeader(title: "Sending \(name) to \(request?.info.name ?? "remote Mac")"))
      parent.command("Stop Sending Microphone", self, #selector(stopSendingMicrophone))
    case .receiving:
      // Read the route when opening the menu. It can change while audio keeps arriving.
      let current = Microphone.defaultInputUID
      if current == Microphone.inputUID {
        menu.addItem(.sectionHeader(title: "Receiving · Tidalock Microphone is the default input"))
      } else {
        menu.addItem(.sectionHeader(title: current == nil
          ? "Receiving · Default input unavailable" : "Receiving · Another input is selected"))
        if current != nil {
          menu.command("Make Tidalock Microphone the Default Input", self, #selector(useMicrophoneAsDefault))
        }
      }
    case .message(let text):
      menu.addItem(.sectionHeader(title: text))
    case nil:
      if role == .main && microphone.advertise(.main) {
        let text = recovery.paused ? "Microphone paused"
          : microphoneSuspended ? "Microphone paused · Reopen the desktop to resume"
          : "Waiting for a desktop connection"
        menu.addItem(.sectionHeader(title: text))
      }
    }
  }

  @objc func stopSendingMicrophone() {
    UserDefaults.standard.set(false, forKey: Microphone.send)
    microphone.stop()
  }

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

  @objc func chooseMicrophone(_ item: NSMenuItem) {
    let uid = item.representedObject as? String
    guard uid != UserDefaults.standard.string(forKey: Microphone.selection) else { return }
    microphone.stop()
    UserDefaults.standard.set(uid, forKey: Microphone.selection)
  }

  @objc func toggleAudio(_ item: NSMenuItem) {
    guard let key = item.representedObject as? String else { return }
    if key == Microphone.send || key == Microphone.receive {
      microphone.stop(resetRoute: true)
      if key == Microphone.send && item.state != .on {
        let peer = pairing?.remoteKey
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
          guard !allowed else { return }
          DispatchQueue.main.async {
            guard self.pairing?.remoteKey == peer else { return }
            UserDefaults.standard.removeObject(forKey: Microphone.send)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Microphone Access Required"
            alert.informativeText =
              "Allow Tidalock in System Settings → Privacy & Security → Microphone, then turn on Send Microphone."
            alert.runModal()
          }
        }
      }
    } else {
      audio.stop()
    }
    UserDefaults.standard.set(item.state != .on, forKey: key)
  }
}
