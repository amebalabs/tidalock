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
  private var playbackFailed = false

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
    playbackFailed = false
    retryAfter = 0
  }

  func poll(_ app: Controller) {
    // The Mac with the viewer is where the person sits, whoever connected first.
    let role: Role = app.host != nil ? .secondary : .main
    guard let video = app.active, !app.waiting, !app.sleeping, !app.sessionInactive,
      !video.nativeDisplay, let pair = app.pairing,
      let peer = app.request, peer.info.key == pair.remoteKey,
      app.host != nil || app.viewer != nil,
      enabled(role)
    else { stop(); return }
    // Omarchy opens every connection itself, so this Mac listens while viewing it.
    let omarchy = video.reverseControl != nil
    let listening = omarchy || role == .secondary
    guard connection == nil, ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
    // Wait for the first decoded frame, but keep audio across capture restarts.
    if role == .secondary && app.host?.readyForAudio != true { return }
    let channel = self.channel
    let mic = channel == .microphone
    if mic && video.reverseControl == false {
      status = .message("The microphone needs control of Omarchy")
      return
    }
    if let problem = setupProblem(role) {
      listener = nil
      status = .message(problem)
      return
    }
    // Omarchy stops announcing itself once connected.
    if !omarchy {
      guard let current = app.discovery.peer, current.ip == peer.ip,
        current.info.key == pair.remoteKey, (mic ? current.info.microphone : current.info.audio) == true
      else {
        listener = nil
        status = .message(mic ? "Waiting for microphone on the other Mac" : "Waiting for audio on the other Mac")
        return
      }
    }

    var accepted: Wire?
    if listening {
      if !mic && role == .secondary { guard #available(macOS 14.2, *) else { return } }
      if listener == nil, let ip = try? bridgeAddress() {
        listener = try? Wire.connect(ip, listen: true, port: channel.port)
      }
      guard let (wire, ip) = listener?.incoming(), ip == peer.ip else {
        if omarchy && status == nil {
          status = .message("Waiting for Omarchy. Audio needs Tidalock 0.9.0 or later there.")
        }
        return
      }
      accepted = wire
    }
    let incoming = accepted
    let identity = app.discovery.identity
    let mute = UserDefaults.standard.bool(forKey: Self.mute)
    let attempt = Connection()
    connection = attempt
    // A failing output can take seconds per attempt. Keep the reason visible.
    if !playbackFailed { status = .message(mic ? "Connecting microphone…" : "Connecting audio…") }
    worker.async {
      var unsupportedRate = false
      var playbackFailed = false
      defer {
        attempt.stop()
        DispatchQueue.main.async { [unsupportedRate, playbackFailed] in
          guard self.connection === attempt else { return }
          self.restoreInput()
          self.connection = nil
          self.playbackFailed = playbackFailed
          if unsupportedRate { self.listener = nil }
          self.retryAfter = ProcessInfo.processInfo.systemUptime + (unsupportedRate ? 15 : 1)
          if mic {
            self.status = .message("Microphone interrupted · Retrying…")
            return
          }
          self.status = .message(unsupportedRate ? Fault.unsupportedAudioRate.rawValue
            : playbackFailed ? Fault.playbackUnavailable.rawValue : "Audio interrupted · Retrying…")
        }
      }
      do {
        // Resolve a missing input locally before opening another channel on the host.
        let sendingMic = mic && role == .main
        let selection = sendingMic ? UserDefaults.standard.string(forKey: Microphone.selection) : nil
        let device = sendingMic ? Microphone.source(selection) : nil
        if sendingMic && device == nil { throw Fault.audioUnavailable }
        let wire = try incoming ?? Wire.connect(peer.ip, listen: false, port: channel.port)
        try attempt.attach(wire)
        let link = try Session(wire, identity: identity, peer: peer.info.key, host: listening,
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
        } else if role == .secondary {
          if #available(macOS 14.2, *) { try Self.transmit(link, mute: mute, ready: ready) }
        } else {
          try Self.receive(link, ready: ready)
        }
      } catch {
        unsupportedRate = (error as? Fault) == .unsupportedAudioRate
        playbackFailed = (error as? Fault) == .playbackUnavailable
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
    let playback: AudioPlayback
    do { playback = try AudioPlayback(format) } catch {
      Logger().error("Audio playback failed to start: \(error.localizedDescription, privacy: .public)")
      throw Fault.playbackUnavailable
    }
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
