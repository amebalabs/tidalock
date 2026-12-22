import AVFoundation
import CoreAudio
import Foundation
import OSLog

// PCM1 is stereo Float32, interleaved in little-endian order. Each authenticated
// record holds 10 ms. MIC1 is mono Float32 at a fixed 48 kHz.
// Keep the tap's rate if Core Audio chooses 44.1 kHz.
struct PCMFormat {
  let rate: Int
  let mono: Bool
  static let microphone = PCMFormat()
  private init() { rate = 48000; mono = true }
  var frames: UInt32 { UInt32(rate / 100) }
  var bytes: Int { Int(frames) * (mono ? 4 : 8) }
  var header: Data { Data((mono ? "MIC1" : "PCM1").utf8) + withUnsafeBytes(of: UInt32(rate).bigEndian) { Data($0) } }

  init(rate: Int) throws {
    guard [44100, 48000, 88200, 96000].contains(rate) else { throw Fault.invalid }
    self.rate = rate
    mono = false
  }

  init(captureRate: Double) throws {
    guard let rate = Int(exactly: captureRate), let format = try? PCMFormat(rate: rate)
    else { throw Fault.unsupportedAudioRate }
    self = format
  }

  init(header: Data) throws {
    guard header.count == 8, header.starts(with: "PCM1".utf8) else { throw Fault.invalid }
    try self.init(rate: header.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian) })
  }
}

final class PCMQueue {
  let ring: OpaquePointer
  let format: PCMFormat
  init(_ format: PCMFormat) throws {
    guard let ring = AudioRingCreate() else { throw Fault.audioUnavailable }
    self.ring = ring
    self.format = format
  }
  deinit { AudioRingDestroy(ring) }

  func read(into data: inout Data) -> Bool {
    guard data.count == format.bytes else { return false }
    return data.withUnsafeMutableBytes {
      let samples = $0.baseAddress!.assumingMemoryBound(to: Float.self)
      return format.mono ? AudioReadMono(ring, samples, format.frames) : AudioRead(ring, samples, format.frames)
    }
  }

  func enqueue(_ data: Data) throws {
    guard data.count == format.bytes else { throw Fault.invalid }
    try data.withUnsafeBytes { bytes in
      let samples = bytes.bindMemory(to: Float.self)
      guard samples.allSatisfy({ $0.isFinite }) else { throw Fault.invalid }
      if format.mono { AudioWriteMono(ring, samples.baseAddress!, format.frames) }
      else { AudioWrite(ring, samples.baseAddress!, format.frames) }
    }
  }

  func transmit(_ link: Session, start: () throws -> Void,
                ready: (PCMFormat) -> Void, check: () throws -> Void = {}) throws {
    try link.send(format.header)
    guard try link.receive(limit: 1, allowIdle: false) == Session.decoded else { throw Fault.invalid }
    // Capture only after the paired receiver has successfully opened the device.
    try link.wire.readTimeout(milliseconds: 2000)
    try start()
    ready(format)
    var data = Data(count: format.bytes)
    var last = ProcessInfo.processInfo.systemUptime
    var pending = 0
    var checked = last
    while true {
      if ProcessInfo.processInfo.systemUptime - checked >= 0.3 {
        try check()
        checked = ProcessInfo.processInfo.systemUptime
      }
      if read(into: &data) {
        try link.send(data)
      } else if !format.mono && ProcessInfo.processInfo.systemUptime - last > 0.2 {
        try link.send(Data()) // Keep silence interruptible, including on unplug.
      } else {
        // A working microphone delivers samples even during silence.
        // A headset may need time to switch profiles before the first block.
        let timeout = pending == 0 ? 4.0 : 1.5
        guard !format.mono || ProcessInfo.processInfo.systemUptime - last < timeout
        else { throw Fault.audioUnavailable }
        Thread.sleep(forTimeInterval: 0.002)
        continue
      }
      last = ProcessInfo.processInfo.systemUptime
      pending += 1
      // Acknowledgements limit the amount of stale audio in the TCP buffer.
      if pending >= 4 {
        guard try link.receive(limit: 1, allowIdle: false) == Session.decoded else { throw Fault.invalid }
        pending -= 1
      }
    }
  }
}

// Smooth queue depth over many device callbacks. Correct small differences
// between hardware clocks at playback only, leaving transmitted samples intact.
struct AudioClock {
  // A 512-frame device callback at 44.1 kHz spans more than one packet.
  // Allow for two callbacks and scheduling jitter before starting playback.
  static let targetBlocks: UInt32 = 3
  private var average = Double(targetBlocks)
  mutating func update(blocks: Double) -> Float {
    average += (blocks - average) * 0.02
    let error = average - Double(Self.targetBlocks)
    guard abs(error) > 0.3 else { return 1 }
    return Float(1 + max(-0.002, min(0.002, error * 0.001)))
  }
}

@available(macOS 14.2, *)
final class SystemAudioTap {
  private var tap: AudioObjectID = 0
  private var device: AudioObjectID = 0
  private var io: AudioDeviceIOProcID?

  func prepare(mute: Bool) throws -> PCMQueue {
    // Never return the microphone feed to the viewer or mute its virtual output.
    var pid = getpid(), process: AudioObjectID = 0, bytes: UInt32 = 4
    var translation = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &translation, 4, &pid, &bytes, &process))
    guard process != 0 else { throw Fault.audioUnavailable }
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
    description.name = "Tidalock System Audio"
    description.isPrivate = true
    description.muteBehavior = mute ? .mutedWhenTapped : .unmuted
    try check(AudioHardwareCreateProcessTap(description, &tap))
    let config: [String: Any] = [
      kAudioAggregateDeviceNameKey: "Tidalock Audio",
      kAudioAggregateDeviceUIDKey: UUID().uuidString,
      kAudioAggregateDeviceIsPrivateKey: true,
      kAudioAggregateDeviceTapAutoStartKey: true,
      kAudioAggregateDeviceTapListKey: [[
        kAudioSubTapUIDKey: description.uuid.uuidString,
        kAudioSubTapDriftCompensationKey: true,
      ]],
    ]
    try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &device))
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain)
    var format = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout.size(ofValue: format))
    try check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format))
    guard format.mFormatID == kAudioFormatLinearPCM, format.mChannelsPerFrame == 2,
      format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
    else { throw Fault.audioUnavailable }
    let queue = try PCMQueue(PCMFormat(captureRate: format.mSampleRate))
    try check(AudioDeviceCreateIOProcIDWithBlock(&io, device, nil) { _, input, _, _, _ in
      AudioCaptureInput(queue.ring, input)
    })
    return queue
  }

  func start() throws {
    guard let io else { throw Fault.audioUnavailable }
    try check(AudioDeviceStart(device, io))
  }

  private func check(_ status: OSStatus) throws {
    guard status == noErr else {
      Logger().error("System audio setup failed (\(status, privacy: .public))")
      throw Fault.audioUnavailable
    }
  }

  func stop() {
    if let io {
      AudioDeviceStop(device, io)
      AudioDeviceDestroyIOProcID(device, io)
      self.io = nil
    }
    if device != 0 { AudioHardwareDestroyAggregateDevice(device); device = 0 }
    if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
  }
  deinit { stop() }
}

final class AudioPlayback {
  let queue: PCMQueue
  private let engine: AVAudioEngine
  private let speed = AVAudioUnitVarispeed()
  private var clock = AudioClock()
  private var count = 0

  init(_ format: PCMFormat, engine: AVAudioEngine = AVAudioEngine()) throws {
    self.engine = engine
    let queue = try PCMQueue(format)
    self.queue = queue
    guard let stereo = AVAudioFormat(standardFormatWithSampleRate: Double(format.rate), channels: 2)
    else { throw Fault.audioUnavailable }
    let target = format.frames * AudioClock.targetBlocks
    let source = AVAudioSourceNode(format: stereo) { silence, _, frames, output in
      silence.pointee = ObjCBool(!AudioRenderStereo(queue.ring, output, frames, target))
      return noErr
    }
    engine.attach(source)
    engine.attach(speed)
    engine.connect(source, to: speed, format: stereo)
    engine.connect(speed, to: engine.mainMixerNode, format: stereo)
    engine.prepare()
    try engine.start()
  }

  func play(_ packet: Data) throws {
    guard engine.isRunning else { throw Fault.audioUnavailable }
    try queue.enqueue(packet)
    let rate = clock.update(blocks: Double(AudioQueued(queue.ring)) / Double(queue.format.frames))
    count += 1
    if count % 20 == 0, speed.rate != rate { speed.rate = rate }
  }
  deinit { engine.stop() }
}
