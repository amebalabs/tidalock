import AVFoundation
import CryptoKit

func microphoneTests() throws {
  var route = MicrophoneRoute()
  var choices = [AudioObjectID]()
  func select(_ id: AudioObjectID) -> Bool { choices.append(id); return true }
  precondition(route.activate(input: 2, current: 1, select: select))
  route.restore(current: 2, select: select)
  route.restore(current: 2, select: select)
  precondition(choices == [2, 1])
  precondition(route.activate(input: 2, current: 1, select: select))
  route.restore(current: 3, select: select)
  precondition(route.activate(input: 2, current: 2, select: select))
  route.restore(current: 2, select: select)
  precondition(!route.activate(input: 0, current: 1, select: select))
  precondition(!route.activate(input: 2, current: 1, select: { _ in false }))
  route.restore(current: 2, select: select)
  precondition(choices == [2, 1, 2])
  print("PASS microphone restoration respects manual changes and failed switches")

  let format = PCMFormat.microphone
  precondition(format.frames == 480 && format.bytes == 1920)
  rejects { _ = try PCMFormat(header: format.header) }
  let source = try PCMQueue(format)
  let capture = MicrophoneCapture(source)
  let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
  let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 480)!
  buffer.frameLength = 480
  let samples = buffer.floatChannelData![0]
  for i in 0..<480 { samples[i] = Float(i) / 480 }
  let expected = Data(bytes: samples, count: format.bytes)
  var sample: CMSampleBuffer?
  var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                  presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
  precondition(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
    makeDataReadyCallback: nil, refcon: nil, formatDescription: mono.formatDescription,
    sampleCount: 480, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
    sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
  precondition(CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: nil,
    blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr)
  for _ in 0..<4 { capture.accept(sample!) }
  precondition(AudioQueued(source.ring) == 1920)
  let sink = try PCMQueue(format)
  rejects { try sink.enqueue(Data(count: format.bytes - 1)) }
  rejects { try sink.enqueue(Data(repeating: 255, count: format.bytes)) }

  let host = Curve25519.KeyAgreement.PrivateKey(), viewer = Curve25519.KeyAgreement.PrivateKey()
  func sockets() -> (Wire, Wire) {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    return (Wire(fd: fds[0]), Wire(fd: fds[1]))
  }
  let (a, b) = sockets(), (c, d) = sockets(), (e, f) = sockets()
  let done = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let video = try Session(a, identity: host, peer: viewer.publicKey.rawRepresentation, host: true)
      rejects {
        _ = try Session(e, identity: host, peer: viewer.publicKey.rawRepresentation,
                        host: true, audioFor: video, channel: .system)
      }
      let mic = try Session(c, identity: host, peer: viewer.publicKey.rawRepresentation,
                            host: true, audioFor: video, channel: .microphone)
      let header = try mic.receive(limit: 8)
      precondition(header == format.header)
      try mic.send(Session.decoded)
      for _ in 0..<4 {
        let packet = try mic.receive(limit: format.bytes)
        precondition(packet == expected)
        try sink.enqueue(packet)
      }
      c.stop()
    } catch { fatalError("Microphone receiver failed: \(error)") }
  }
  let video = try Session(b, identity: viewer, peer: host.publicKey.rawRepresentation, host: false)
  rejects {
    _ = try Session(f, identity: viewer, peer: host.publicKey.rawRepresentation,
                    host: false, audioFor: video, channel: .microphone)
  }
  let mic = try Session(d, identity: viewer, peer: host.publicKey.rawRepresentation,
                        host: false, audioFor: video, channel: .microphone)
  var started = false
  rejects { try source.transmit(mic, start: { started = true }, ready: { _ in }) }
  precondition(started && done.wait(timeout: .now() + 3) == .success)
  for _ in 0..<4 {
    AudioRenderMono(sink.ring, buffer.mutableAudioBufferList, 1440)
    precondition(Data(bytes: samples, count: format.bytes) == expected)
  }
  AudioRenderMono(sink.ring, buffer.mutableAudioBufferList, 1440)
  precondition(Data(bytes: samples, count: format.bytes) == Data(count: format.bytes))
  print("PASS synthetic mic capture, independent channel, authenticated reverse PCM and silent underrun")
}
