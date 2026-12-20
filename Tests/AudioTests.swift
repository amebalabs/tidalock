import AVFoundation
import CryptoKit
import Foundation

func audioTests() throws {
  let format = try PCMFormat(rate: 48000)
  precondition(format.bytes == 3840)
  for rate in [44100, 48000, 88200, 96000] {
    let capture = try PCMFormat(captureRate: Double(rate))
    precondition(capture.rate == rate)
  }
  for rate in [192000.0, 48000.5, Double.nan] {
    do {
      _ = try PCMFormat(captureRate: rate)
      fatalError("Expected unsupported capture rate")
    } catch Fault.unsupportedAudioRate {}
  }
  rejects { _ = try PCMFormat(rate: 0) }
  rejects { _ = try PCMFormat(header: Data("PCM1".utf8)) }
  rejects { _ = try PCMFormat(header: Data(repeating: 1, count: 8)) }
  let queue = try PCMQueue(format)
  rejects { try queue.enqueue(Data(count: format.bytes - 1)) }
  var bad = Data(count: format.bytes)
  withUnsafeBytes(of: Float.nan) { bad.replaceSubrange(0..<4, with: $0) }
  rejects { try queue.enqueue(bad) }

  let stereo = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
  let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: format.frames)!
  buffer.frameLength = format.frames
  let channels = buffer.floatChannelData!
  let n = Int(format.frames)
  for i in 0..<n {
    channels[0][i] = Float(i) / 1000
    channels[1][i] = Float(-i) / 1000
  }
  AudioCaptureInput(queue.ring, buffer.audioBufferList)
  var packet = Data(count: format.bytes)
  precondition(queue.read(into: &packet))
  func render() -> Bool {
    AudioRenderStereo(queue.ring, buffer.mutableAudioBufferList, format.frames, 2 * format.frames)
  }
  try queue.enqueue(packet)
  precondition(!render() && channels[0][n - 1] == 0)
  for _ in 0..<500 {
    try queue.enqueue(packet)
    precondition(render())
    for i in 0..<n {
      precondition(channels[0][i] == Float(i) / 1000 && channels[1][i] == Float(-i) / 1000)
    }
  }
  precondition(render() && !render() && AudioUnderruns(queue.ring) == 1)
  for _ in 0..<24 { try queue.enqueue(packet) }
  precondition(render() && AudioDrops(queue.ring) > 0 && AudioQueued(queue.ring) <= format.frames)
  var clock = AudioClock()
  precondition(clock.update(blocks: 3) == 1)
  for _ in 0..<200 { _ = clock.update(blocks: 4) }
  precondition(clock.update(blocks: 4) > 1)
  for _ in 0..<200 { _ = clock.update(blocks: 1) }
  precondition(clock.update(blocks: 1) < 1)
  print("PASS PCM stereo, 500 callbacks, priming, underrun, bounded latency and drift correction")

  // A 512-frame output callback leaves 416 frames after two reads at 48 kHz.
  let gap = try PCMQueue(format)
  let device = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 512)!
  device.frameLength = 512
  func renderDevice() -> Bool {
    AudioRenderStereo(gap.ring, device.mutableAudioBufferList, 512, format.frames * AudioClock.targetBlocks)
  }
  for _ in 0..<3 { try gap.enqueue(packet) }
  precondition(renderDevice() && renderDevice())
  for _ in 0..<6 { precondition(!renderDevice()) }
  precondition(AudioQueued(gap.ring) == 416 && AudioDrops(gap.ring) == 0)
  for _ in 0..<20 { precondition(!renderDevice()) }
  precondition(AudioQueued(gap.ring) == 0 && AudioDrops(gap.ring) == 1)
  for _ in 0..<3 { try gap.enqueue(Data(count: format.bytes)) }
  precondition(renderDevice() && device.floatChannelData![0][1] == 0)
  print("PASS short audio gaps retain samples and prolonged gaps discard stale audio")

  // Render through the actual source node, varispeed unit and mixer without
  // opening a device or making any sound.
  let engine = AVAudioEngine()
  try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: format.frames)
  let playback = try AudioPlayback(format, engine: engine)
  for _ in 0..<3 { try playback.play(packet) }
  var audible = 0
  for _ in 0..<100 {
    try playback.play(packet)
    let status = try engine.renderOffline(format.frames, to: buffer)
    precondition(status == .success)
    if abs(channels[0][n / 2]) > 0.01 && abs(channels[0][n / 2] + channels[1][n / 2]) < 0.001 {
      audible += 1
    }
  }
  precondition(audible > 90)
  print("PASS offline stereo playback through AVAudioEngine")

  // Reproduce 44.1 kHz capture in 512-frame bursts and a 48 kHz viewer.
  // Deliver 10 ms packets whenever the tap has a whole packet available.
  let native = try PCMFormat(rate: 44100)
  let mixed = AVAudioEngine()
  try mixed.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 512)
  let player = try AudioPlayback(native, engine: mixed)
  let output = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 512)!
  let samples = Data(repeating: 0, count: native.bytes)
  var sent = 0
  for block in 0..<12000 {
    // Every 200 ms, simulate 5 ms of extra delivery time.
    let elapsed = block * 512 - (block % 19 == 1 ? 240 : 0)
    let available = (elapsed * native.rate / 48000 / 512) * 512 / Int(native.frames)
    while sent < available {
      try player.play(samples)
      sent += 1
    }
    let status = try mixed.renderOffline(512, to: output)
    precondition(status == .success)
  }
  precondition(AudioUnderruns(player.queue.ring) == 0 && AudioDrops(player.queue.ring) == 0)
  print("PASS 128 seconds of 44.1 kHz capture bursts rendered at 48 kHz without underruns")

  let host = Curve25519.KeyAgreement.PrivateKey()
  let viewer = Curve25519.KeyAgreement.PrivateKey()
  func sockets() -> (Wire, Wire) {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (Wire(fd: fds[0]), Wire(fd: fds[1]))
  }
  let (a, b) = sockets(), (c, d) = sockets()
  let done = DispatchSemaphore(value: 0)
  let original = packet
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let video = try Session(a, identity: host, peer: viewer.publicKey.rawRepresentation, host: true)
      let audio = try Session(c, identity: host, peer: viewer.publicKey.rawRepresentation,
                              host: true, audioFor: video)
      try audio.send(format.header)
      for _ in 0..<200 {
        try audio.send(original)
        let ack = try audio.receive(limit: 1)
        precondition(ack == Session.decoded)
      }
      c.stop()
      try video.send(Data([1]))
    } catch { fatalError("Audio host failed: \(error)") }
  }
  let video = try Session(b, identity: viewer, peer: host.publicKey.rawRepresentation, host: false)
  let audio = try Session(d, identity: viewer, peer: host.publicKey.rawRepresentation,
                          host: false, audioFor: video)
  let decoded = try PCMFormat(header: audio.receive(limit: 8))
  precondition(decoded.rate == format.rate)
  for _ in 0..<200 {
    let bytes = try audio.receive(limit: decoded.bytes, allowIdle: false)
    precondition(bytes == original)
    try audio.send(Session.decoded)
  }
  rejects { _ = try audio.receive(limit: decoded.bytes, allowIdle: false) }
  let message = try video.receive(limit: 1)
  precondition(message == Data([1]) && done.wait(timeout: .now() + 3) == .success)
  print("PASS 200 authenticated lossless audio packets and independent video after audio stop")

  // A second display connection between the same Macs must not accept audio
  // belonging to the previous display session.
  let (e, f) = sockets(), (g, h) = sockets()
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let other = try Session(e, identity: host, peer: viewer.publicKey.rawRepresentation, host: true)
      rejects {
        _ = try Session(g, identity: host, peer: viewer.publicKey.rawRepresentation,
                        host: true, audioFor: other)
      }
    } catch { fatalError("Second display setup failed: \(error)") }
  }
  _ = try Session(f, identity: viewer, peer: host.publicKey.rawRepresentation, host: false)
  rejects {
    _ = try Session(h, identity: viewer, peer: host.publicKey.rawRepresentation,
                    host: false, audioFor: video)
  }
  precondition(done.wait(timeout: .now() + 3) == .success)
  print("PASS audio is scoped to the current display session")
}
