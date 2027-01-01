import Darwin
import Foundation
import OSLog

// Local debugging only. Measure the pipeline at each boundary without
// storing image data, input values, machine names or network addresses.
final class FrameRate {
  private let name: String
  private let lock = NSLock()
  private var first = 0.0
  private var last = 0.0
  private var longest = 0.0
  private var count = 0
  private var bytes = 0
  private var work = 0.0
  // The inspector samples these independently of the log window. Quiet
  // desktops don't emit frames, so a timer, not the next frame, ends a sample.
  struct Totals: Equatable {
    var count = 0
    var bytes = 0
    var seconds = 0.0
    var skipped = 0
  }
  private var total = Totals()
  private var lastSequence = -1
  var totals: Totals { lock.withLock { total } }
  private let trace: FrameTrace?
  init(_ name: String, trace: FrameTrace? = .shared) {
    self.name = name
    switch name {
    case "Capture", "Encode and send", "Capture to decode reply", "Decode", "Present":
      self.trace = trace
    default:
      self.trace = nil
    }
  }
  static var time: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

  func mark(at now: Double = FrameRate.time, size: Int = 0, started: Double? = nil,
            sequence: Int? = nil) {
    lock.lock()
    defer { lock.unlock() }
    guard now > last else { return }
    if let sequence {
      // A resize, retry or return from another Space can redraw a cached frame.
      guard sequence > lastSequence else { return }
      total.skipped += sequence - lastSequence - 1
      lastSequence = sequence
    }
    total.count += 1
    total.bytes += size
    let elapsed = started.map { max(0, now - $0) }
    if let elapsed { total.seconds += elapsed }
    trace?.record(stage: name, time: now, bytes: size, elapsed: elapsed, sequence: sequence)
    defer { last = now }
    if first == 0 || now - last > 0.5 {
      reset(now)
      return
    }
    count += 1
    bytes += size
    if let started { work += now - started }
    longest = max(longest, now - last)
    guard now - first >= 0.995 else { return }
    let fps = Int((Double(count) / (now - first)).rounded())
    let gap = Int((longest * 1000).rounded())
    let us = Int(work * 1e6 / Double(count))
    let kb = bytes / count / 1000
    Logger(subsystem: "com.melonamin.tidalock", category: "frames").debug(
      "\(self.name,privacy:.public) \(fps,privacy:.public) fps, longest gap \(gap,privacy:.public) ms, mean \(us,privacy:.public) us, \(kb,privacy:.public) kB/frame"
    )
    reset(now)
  }

  private func reset(_ now: Double) {
    first = now
    count = 0
    bytes = 0
    work = 0
    longest = 0
  }
}

// One opt-in CSV per process. Timestamps use the same monotonic clock as mark().
final class FrameTrace: @unchecked Sendable {
  static let shared: FrameTrace? = {
    guard let trace = FrameTrace(directory: ProcessInfo.processInfo.environment["TIDALOCK_TRACE_DIR"])
    else { return nil }
    atexit { FrameTrace.shared?.flush() }
    return trace
  }()

  private struct Sample {
    let stage: String
    let time: Double
    let bytes: Int
    let elapsed: Double?
    let sequence: Int?
  }

  let url: URL
  private let lock = NSLock()
  private var pending: [Sample] = []
  private var scheduled = false
  private var failed = false
  private let writer = DispatchQueue(label: "com.melonamin.tidalock.frame-trace", qos: .utility)
  private var file: FileHandle?  // Writer queue only.

  init?(directory: String?) {
    guard let directory, directory.hasPrefix("/") else { return nil }
    url = URL(fileURLWithPath: directory, isDirectory: true)
      .appendingPathComponent("frames-\(UUID().uuidString).csv")
  }

  // Only FrameRate's allowlisted stages reach here. Never queue one closure per frame:
  // a stalled disk costs at most one in-flight batch and one pending batch.
  fileprivate func record(stage: String, time: Double, bytes: Int, elapsed: Double?, sequence: Int?) {
    lock.withLock {
      guard !failed, pending.count < 1024 else { return }
      pending.append(Sample(stage: stage, time: time, bytes: bytes, elapsed: elapsed, sequence: sequence))
      guard !scheduled else { return }
      scheduled = true
      writer.asyncAfter(deadline: .now() + .milliseconds(250)) { self.drain(scheduled: true) }
    }
  }

  func flush() {
    writer.sync { drain(scheduled: false) }
  }

  private func drain(scheduled: Bool) {
    let batch = lock.withLock {
      // A synchronous flush doesn't cancel the outstanding delayed drain.
      if scheduled { self.scheduled = false }
      let batch = pending
      pending = []
      return batch
    }
    guard !batch.isEmpty else { return }
    do {
      var csv = ""
      if file == nil {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
          withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        csv = "uptime_s,stage,bytes,elapsed_s,sequence\n"
      }
      for sample in batch {
        let elapsed = sample.elapsed.map { String($0) } ?? ""
        let sequence = sample.sequence.map { String($0) } ?? ""
        csv += "\(sample.time),\(sample.stage),\(sample.bytes),\(elapsed),\(sequence)\n"
      }
      try file?.write(contentsOf: Data(csv.utf8))
    } catch {
      file = nil
      lock.withLock {
        failed = true
        pending = []
      }
    }
  }
}
