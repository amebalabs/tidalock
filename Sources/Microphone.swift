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

  static var defaultInputUID: String? {
    let id = defaultInput
    guard id != 0 else { return nil }
    var property = address(kAudioDevicePropertyDeviceUID)
    var uid: CFString?
    var size = UInt32(MemoryLayout<CFString?>.size)
    let status = withUnsafeMutablePointer(to: &uid) {
      AudioObjectGetPropertyData(id, &property, 0, nil, &size, $0)
    }
    return status == noErr ? uid as String? : nil
  }

  static func select(_ uid: String) -> Bool {
    let id = device(uid)
    var property = address(kAudioHardwarePropertyDefaultInputDevice)
    var value = id
    return id != 0 && AudioObjectSetPropertyData(system, &property, 0, nil, 4, &value) == noErr
  }

  static func discovery() -> AVCaptureDevice.DiscoverySession {
    AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio,
                                     position: .unspecified)
  }

  struct InputChoice: Equatable {
    let uid: String?
    let name: String
    var available = true

    static func choices(_ devices: [InputChoice], system: String?, selected: String?) -> [InputChoice] {
      let inputs = devices.filter { $0.uid != inputUID }
      let name = inputs.first { $0.uid == system }?.name
      var choices = [InputChoice(uid: nil, name: name.map { "System Default (\($0))" } ?? "System Default")]
      choices += inputs
      if let selected, !inputs.contains(where: { $0.uid == selected }) {
        choices.append(InputChoice(uid: selected, name: "Disconnected Microphone", available: false))
      }
      return choices
    }
  }

  static func sourceUID(_ selection: String?, system: @autoclosure () -> String?) -> String? {
    guard let uid = selection ?? system(), uid != inputUID else { return nil }
    return uid
  }

  static func source(_ selection: String?) -> AVCaptureDevice? {
    guard let uid = sourceUID(selection, system: defaultInputUID) else { return nil }
    return discovery().devices.first { $0.uniqueID == uid && $0.isConnected }
  }
}

// Core Audio object IDs can change when a device is reconnected. Save the UID
// before switching so the next launch can also recover after an unclean exit.
struct MicrophoneRoute {
  private let defaults: UserDefaults
  private let previous = "previousMicrophoneUID"
  private var active = false
  private var manual = false

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  mutating func activate(current: String?, select: (String) -> Bool, explicit: Bool = false) -> Bool {
    guard !manual || explicit, let current else { return false }
    if current != Microphone.inputUID {
      defaults.set(current, forKey: previous)
      guard select(Microphone.inputUID) else {
        defaults.removeObject(forKey: previous)
        return false
      }
    }
    manual = false
    active = true
    return true
  }

  mutating func restore(current: @autoclosure () -> String?, select: (String) -> Bool) {
    defer { active = false }
    let uid = defaults.string(forKey: previous)
    guard active || uid != nil, let current = current() else { return }
    if current != Microphone.inputUID {
      if active { manual = true }
    } else if let uid, !select(uid) {
      return // The previous device may still be reconnecting.
    }
    defaults.removeObject(forKey: previous)
  }
}

final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
  private let queue: PCMQueue
  private let session = AVCaptureSession()
  private let output = AVCaptureAudioDataOutput()
  private let callbacks = DispatchQueue(label: "microphone.capture", qos: .userInitiated)

  init(_ queue: PCMQueue) { self.queue = queue }

  var isRunning: Bool { session.isRunning }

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
    }) == noErr, let io else { throw Fault.audioUnavailable }
    self.io = io
    guard AudioDeviceStart(device, io) == noErr else {
      AudioDeviceStop(device, io)
      AudioDeviceDestroyIOProcID(device, io)
      self.io = nil
      throw Fault.audioUnavailable
    }
  }

  deinit {
    if let io {
      AudioDeviceStop(device, io)
      AudioDeviceDestroyIOProcID(device, io)
    }
  }
}
