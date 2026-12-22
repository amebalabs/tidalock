import AVFoundation
import CoreAudio

enum Microphone {
  static let send = "sendMicrophone"
  static let receive = "receiveMicrophone"
  static let selection = "microphoneUID"
  static let inputUID = "com.melonamin.tidalock.microphone.input"
  static let feedUID = "com.melonamin.tidalock.microphone.feed"

  private static let system = AudioObjectID(kAudioObjectSystemObject)

  private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
  }

  static func device(_ uid: String) -> AudioObjectID {
    var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
    var id: AudioObjectID = 0, size: UInt32 = 4
    var key = uid as CFString
    let status = withUnsafePointer(to: &key) {
      AudioObjectGetPropertyData(system, &property, UInt32(MemoryLayout<CFString>.size),
                                 $0, &size, &id)
    }
    return status == noErr ? id : 0
  }

  static var installed: Bool { device(inputUID) != 0 && device(feedUID) != 0 }

  static var defaultInput: AudioObjectID {
    var property = address(kAudioHardwarePropertyDefaultInputDevice)
    var id: AudioObjectID = 0, size: UInt32 = 4
    return AudioObjectGetPropertyData(system, &property, 0, nil, &size, &id) == noErr
      ? id : 0
  }

  static func select(_ id: AudioObjectID) -> Bool {
    var property = address(kAudioHardwarePropertyDefaultInputDevice)
    var value = id
    return id != 0 && AudioObjectSetPropertyData(system, &property, 0, nil, 4, &value) == noErr
  }

  static var sources: [AVCaptureDevice] {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio,
                                     position: .unspecified).devices.filter {
      $0.uniqueID != inputUID && $0.hasMediaType(.audio)
    }
  }

  static func source(_ selection: String?) -> AVCaptureDevice? {
    if let selection { return sources.first { $0.uniqueID == selection } }
    let id = defaultInput
    guard id != 0 else { return nil }
    return sources.first { device($0.uniqueID) == id }
  }
}

// Owned by the main thread. Leave a subsequent choice in Sound Settings alone.
struct MicrophoneRoute {
  private var previous: AudioObjectID?
  private var routed: AudioObjectID?
  mutating func activate(input: AudioObjectID, current: AudioObjectID,
                         select: (AudioObjectID) -> Bool) -> Bool {
    guard input != 0 else { return false }
    if current == input { return true }
    guard select(input) else { return false }
    previous = current
    routed = input
    return true
  }
  mutating func restore(current: AudioObjectID, select: (AudioObjectID) -> Bool) {
    defer { previous = nil; routed = nil }
    if current == routed, let previous, previous != 0 { _ = select(previous) }
  }
}

final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let queue: PCMQueue
  private let session = AVCaptureSession()
  private let output = AVCaptureAudioDataOutput()
  private let callbacks = DispatchQueue(label: "microphone.capture", qos: .userInitiated)

  init(_ queue: PCMQueue) { self.queue = queue }

  func start(_ device: AVCaptureDevice) throws {
    let input = try AVCaptureDeviceInput(device: device)
    guard session.canAddInput(input) else { throw Fault.audioUnavailable }
    session.addInput(input)
    output.audioSettings = [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
      AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
      AVLinearPCMIsNonInterleaved: false,
    ]
    output.setSampleBufferDelegate(self, queue: callbacks)
    guard session.canAddOutput(output) else { throw Fault.audioUnavailable }
    session.addOutput(output)
    session.startRunning()
    guard session.isRunning else { throw Fault.audioUnavailable }
  }

  func stop() {
    output.setSampleBufferDelegate(nil, queue: nil)
    session.stopRunning()
  }

  func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                     from connection: AVCaptureConnection) {
    accept(sample)
  }

  func accept(_ sample: CMSampleBuffer) {
    guard let format = sample.formatDescription?.audioStreamBasicDescription,
      format.mSampleRate == 48000, format.mChannelsPerFrame == 1, format.mBytesPerFrame == 4,
      format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
      let block = sample.dataBuffer, sample.numSamples > 0, sample.numSamples <= 8192 else { return }
    var data: UnsafeMutablePointer<Int8>?
    var length = 0
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &length,
      totalLengthOut: nil, dataPointerOut: &data) == noErr, let data, length == 4 * sample.numSamples
    else { return }
    _ = data.withMemoryRebound(to: Float.self, capacity: sample.numSamples) {
      AudioWriteMono(queue.ring, $0, UInt32(sample.numSamples))
    }
  }
}

final class MicrophoneFeed {
  private let device: AudioObjectID
  private var io: AudioDeviceIOProcID?
  let queue: PCMQueue

  init() throws {
    let device = Microphone.device(Microphone.feedUID)
    guard device != 0, Microphone.device(Microphone.inputUID) != 0 else { throw Fault.audioUnavailable }
    self.device = device
    let queue = try PCMQueue(.microphone)
    self.queue = queue
    // Bind directly to the hidden output. Never fall back to the speakers.
    let target = queue.format.frames * AudioClock.targetBlocks
    guard AudioDeviceCreateIOProcIDWithBlock(&io, device, nil, { _, _, _, output, _ in
      AudioRenderMono(queue.ring, output, target)
    }) == noErr, let io, AudioDeviceStart(device, io) == noErr else { throw Fault.audioUnavailable }
  }

  deinit {
    if let io {
      AudioDeviceStop(device, io)
      AudioDeviceDestroyIOProcID(device, io)
    }
  }
}
