import AppKit
import CryptoKit
import OSLog

// Only the current, approved Mac display session may start an audio channel.
// Use a dedicated serial worker so a slow output device cannot block video.
final class AudioLink {
  static let share = "shareSystemAudio"
  static let play = "playRemoteAudio"
  static let mute = "muteSharedMac"
  private static let port: UInt16 = 49381
  private let worker = DispatchQueue(label: "audio.link", qos: .userInitiated)
  private var listener: Wire?
  private var connection: Connection?
  private var retryAfter: TimeInterval = 0
  private(set) var status: String?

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
    func stop() {
      lock.lock()
      defer { lock.unlock() }
      cancelled = true
      wire?.stop()
    }
  }

  func stop() {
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
      sharing ? app.host?.readyForAudio == true : app.viewer != nil,
      UserDefaults.standard.bool(forKey: sharing ? Self.share : Self.play)
    else { stop(); return }
    guard connection == nil, ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
    guard let current = app.discovery.peer, current.ip == peer.ip,
      current.info.key == pair.remoteKey, current.info.audio == true
    else { status = "Waiting for audio on the other Mac"; return }

    var accepted: Wire?
    if sharing {
      guard #available(macOS 14.2, *) else { return }
      if listener == nil, let ip = try? bridgeAddress() {
        listener = try? Wire.connect(ip, listen: true, port: Self.port)
      }
      guard let (wire, ip) = listener?.incoming(), ip == peer.ip else { return }
      accepted = wire
    }
    let incoming = accepted
    let identity = app.discovery.identity
    let mute = UserDefaults.standard.bool(forKey: Self.mute)
    let attempt = Connection()
    connection = attempt
    status = "Connecting audio…"
    worker.async {
      defer {
        attempt.stop()
        DispatchQueue.main.async {
          guard self.connection === attempt else { return }
          self.connection = nil
          self.retryAfter = ProcessInfo.processInfo.systemUptime + 1
          self.status = "Audio interrupted · Retrying…"
        }
      }
      do {
        let wire = try incoming ?? Wire.connect(peer.ip, listen: false, port: Self.port)
        try attempt.attach(wire)
        let link = try Session(wire, identity: identity, peer: peer.info.key, host: sharing, audioFor: video)
        try wire.readTimeout(milliseconds: 2000)
        let ready: (PCMFormat) -> Void = { format in
          Logger().notice("Lossless stereo connected at \(format.rate, privacy: .public) Hz")
          DispatchQueue.main.async {
            guard self.connection === attempt else { return }
            self.status = "Lossless PCM · \(Double(format.rate) / 1000) kHz · Stereo"
          }
        }
        if sharing {
          if #available(macOS 14.2, *) { try Self.transmit(link, mute: mute, ready: ready) }
        } else {
          try Self.receive(link, ready: ready)
        }
      } catch {
        Logger().info("Audio channel stopped: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  @available(macOS 14.2, *)
  private static func transmit(_ link: Session, mute: Bool, ready: (PCMFormat) -> Void) throws {
    let tap = SystemAudioTap()
    defer { tap.stop() }
    let queue = try tap.start(mute: mute)
    try link.send(queue.format.header)
    guard try link.receive(limit: 1, allowIdle: false) == Session.decoded else { throw Fault.invalid }
    ready(queue.format)
    var data = Data(count: queue.format.bytes)
    var last = FrameRate.time
    var pending = 0
    while true {
      if queue.read(into: &data) {
        try link.send(data)
      } else if FrameRate.time - last > 0.2 {
        try link.send(Data()) // Keep silence interruptible, including on unplug.
      } else {
        Thread.sleep(forTimeInterval: 0.002)
        continue
      }
      last = FrameRate.time
      pending += 1
      // Acknowledgements limit the amount of stale audio in the TCP buffer.
      if pending >= 4 {
        guard try link.receive(limit: 1, allowIdle: false) == Session.decoded else { throw Fault.invalid }
        pending -= 1
      }
    }
  }

  private static func receive(_ link: Session, ready: (PCMFormat) -> Void) throws {
    let format = try PCMFormat(header: link.receive(limit: 8, allowIdle: false))
    let playback = try AudioPlayback(format)
    try link.send(Session.decoded)
    ready(format)
    let diagnostics = CommandLine.arguments.contains("--audio-test")
    var packets = 0, signal = false
    while true {
      let packet = try link.receive(limit: format.bytes, allowIdle: false)
      if !packet.isEmpty {
        try playback.play(packet)
        if diagnostics {
          packets += 1
          if !signal && packet.withUnsafeBytes({ $0.bindMemory(to: Float.self).contains { abs($0) > 0.0001 } }) {
            signal = true
            Logger().notice("Audio test signal received")
          }
          if packets % 500 == 0 {
            let ring = playback.queue.ring
            Logger().notice("Audio test packets \(packets,privacy:.public), queued \(AudioQueued(ring),privacy:.public), underruns \(AudioUnderruns(ring),privacy:.public), drops \(AudioDrops(ring),privacy:.public)")
          }
        }
      }
      try link.send(Session.decoded)
    }
  }
}

extension Controller {
  func audioMenu(_ parent: NSMenu) {
    guard let role, pairing != nil, active?.reverseControl == nil,
      active?.nativeDisplay != true else { return }
    let menu = parent.submenu("Audio")
    func option(_ title: String, _ key: String) -> NSMenuItem {
      let item = menu.command(title, self, #selector(toggleAudio(_:)))
      item.representedObject = key
      item.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
      return item
    }
    if role == .secondary {
      guard #available(macOS 14.2, *) else {
        menu.addItem(.sectionHeader(title: "Sharing requires macOS 14.2"))
        return
      }
      let share = option("Share System Audio", AudioLink.share)
      share.toolTip = "Share all app sounds on this Mac, including notifications. No microphone."
      option("Mute This Mac While Streaming", AudioLink.mute).toolTip =
        "Silence local playback only while the remote Mac is receiving audio."
    } else {
      _ = option("Play Remote Audio", AudioLink.play)
      menu.addItem(.sectionHeader(title: "Output · System Default"))
    }
    if let status = audio.status { menu.addItem(.sectionHeader(title: status)) }
  }

  @objc func toggleAudio(_ item: NSMenuItem) {
    guard let key = item.representedObject as? String else { return }
    audio.stop()
    UserDefaults.standard.set(item.state != .on, forKey: key)
  }
}
