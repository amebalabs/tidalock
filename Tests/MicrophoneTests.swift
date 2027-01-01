import AVFoundation
import CryptoKit

func microphoneTests() throws {
  let suite = "TidalockTests.\(UUID().uuidString)"
  let defaults = UserDefaults(suiteName: suite)!
  defer { defaults.removePersistentDomain(forName: suite) }
  let virtualUID = Microphone.inputUID
  typealias Choice = Microphone.InputChoice
  let inputs = [Choice(uid: "usb", name: "Wave"), Choice(uid: "usb2", name: "Wave"),
                Choice(uid: virtualUID, name: "Tidalock Microphone")]
  let picker = Choice.choices(inputs, system: "usb2", selected: "usb")
  precondition(picker.map(\.uid) == [nil, "usb", "usb2"] && picker[0].name == "System Default (Wave)")
  let missing = Choice.choices(inputs, system: virtualUID, selected: "missing")
  precondition(missing[0].name == "System Default")
  precondition(missing.last?.uid == "missing" && missing.last?.available == false)
  precondition(Choice.choices([], system: nil, selected: nil) == [Choice(uid: nil, name: "System Default")])
  print("PASS microphone picker preserves duplicate names, missing inputs and system default")

  // Revalidate the device opened before the handshake, even before the first packet.
  let opened = Microphone.sourceUID(nil, system: "usb")
  precondition(opened == "usb")
  precondition(Microphone.sourceUID(nil, system: "usb2") != opened)
  precondition(Microphone.sourceUID(nil, system: nil) == nil)
  precondition(Microphone.sourceUID(nil, system: virtualUID) == nil)
  precondition(Microphone.sourceUID(virtualUID, system: "usb2") == nil)
  precondition(Microphone.sourceUID("usb", system: "usb2") == opened)
  precondition(Microphone.sourceUID("usb", system: nil) == opened)
  print("PASS microphone source follows only an eligible default and never substitutes a pinned input")

  var route = MicrophoneRoute(defaults: defaults)
  var devices = [virtualUID: 2, "usb": 1]
  var choices = [Int]()
  func select(_ uid: String) -> Bool {
    guard let id = devices[uid] else { return false }
    choices.append(id)
    return true
  }

  precondition(route.activate(current: "usb", select: select))
  route.restore(current: virtualUID, select: select)
  route.restore(current: virtualUID, select: select)
  precondition(choices == [2, 1])
  precondition(route.activate(current: "usb", select: select))
  route.restore(current: "other", select: select)
  precondition(!route.activate(current: "other", select: select))
  precondition(choices == [2, 1, 2])
  route = MicrophoneRoute(defaults: defaults)
  precondition(route.activate(current: virtualUID, select: select))
  route.restore(current: virtualUID, select: select)
  precondition(!route.activate(current: "usb", select: { _ in false }))
  route.restore(current: virtualUID, select: select)
  precondition(choices == [2, 1, 2])
  precondition(route.activate(current: virtualUID, select: select))
  route.restore(current: "other", select: select)
  precondition(!route.activate(current: "other", select: select))
  route = MicrophoneRoute(defaults: defaults)
  print("PASS microphone restoration respects manual changes across retries and failed switches")

  precondition(route.activate(current: "usb", select: select))
  devices.removeValue(forKey: "usb")
  var relaunched = MicrophoneRoute(defaults: UserDefaults(suiteName: suite)!)
  relaunched.restore(current: virtualUID, select: select)
  devices["usb"] = 9
  relaunched.restore(current: virtualUID, select: select)
  relaunched.restore(current: virtualUID, select: select)
  precondition(choices == [2, 1, 2, 2, 9])
  print("PASS microphone recovery after relaunch and device re-enumeration")

  devices["other"] = 3
  precondition(relaunched.activate(current: "usb", select: select))
  relaunched.restore(current: "other", select: select)
  precondition(!relaunched.activate(current: "other", select: { _ in false }, explicit: true))
  precondition(!relaunched.activate(current: "other", select: select))
  precondition(relaunched.activate(current: "other", select: select, explicit: true))
  relaunched.restore(current: virtualUID, select: select)
  precondition(choices.suffix(3) == [2, 2, 3])
  print("PASS explicitly reselecting Tidalock restores the latest manual input")

  let format = PCMFormat.microphone
  precondition(format.frames == 480 && format.bytes == 1920)
  rejects { _ = try PCMFormat(header: format.header) }
  let burst = try PCMQueue(format)
  let large = (0..<4096).map { Float($0) / 4096 }
  precondition(AudioWriteMono(burst.ring, large, 4096))
  var block = Data(count: format.bytes)
  for offset in stride(from: 0, to: 3840, by: 480) {
    precondition(burst.read(into: &block))
    precondition(block == large.withUnsafeBytes { Data($0[(offset * 4)..<((offset + 480) * 4)]) })
  }
  precondition(AudioQueued(burst.ring) == 256)
  print("PASS large microphone callbacks retain every frame across network blocks")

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
                        host: true, boundTo: video, channel: .system)
      }
      let mic = try Session(c, identity: host, peer: viewer.publicKey.rawRepresentation,
                            host: true, boundTo: video, channel: .microphone)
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
                    host: false, boundTo: video, channel: .microphone)
  }
  let mic = try Session(d, identity: viewer, peer: host.publicKey.rawRepresentation,
                        host: false, boundTo: video, channel: .microphone)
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
