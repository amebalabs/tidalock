import CoreServices
import Darwin
import Foundation

// Files travel on their own channel so a long copy can't hold up video, input
// or the clipboard. Either end can send. A batch is staged beside its
// destination and only appears there once every byte has arrived.
//
// Records start with a type byte. Integers are big-endian.
enum TransferRecord: Equatable {
  case begin(total: UInt64, label: String)
  case drop(CGPoint, total: UInt64, label: String)

  static func normalized(_ point: CGPoint) -> Bool {
    (0...1).contains(point.x) && (0...1).contains(point.y)
  }
  case folder(path: String)
  case file(path: String, size: UInt64, modified: Int64, executable: Bool)
  case link(path: String, target: String)
  case data(Data)
  case end
  case cancel
  // The receiver sends exactly one of these for every batch. The sender waits for it before the next batch,
  // so a late reply can't be taken for another batch's.
  case done
  case failed(String)
  case cancelled
  // A zero offer revokes the previous copy. No local path crosses the wire.
  case offer(UInt64), request(UInt64), expired(UInt64)
  case paste(UInt64, total: UInt64, label: String)

  static let chunk = 1024 * 1024
  static let limit = chunk + 1

  var encoded: Data {
    func number<T: FixedWidthInteger>(_ value: T) -> Data {
      withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
    switch self {
    case .begin(let total, let label): return Data([1]) + number(total) + Data(label.utf8)
    case .drop(let point, let total, let label):
      let coordinates = number(Double(point.x).bitPattern) + number(Double(point.y).bitPattern)
      return Data([16]) + coordinates + number(total) + Data(label.utf8)
    case .folder(let path): return Data([2]) + Data(path.utf8)
    case .file(let path, let size, let modified, let executable):
      return Data([3]) + number(size) + number(modified) + Data([executable ? 1 : 0]) + Data(path.utf8)
    case .link(let path, let target):
      return Data([4]) + number(UInt16(clamping: path.utf8.count)) + Data(path.utf8) + Data(target.utf8)
    case .data(let bytes): return Data([5]) + bytes
    case .end: return Data([6])
    case .cancel: return Data([7])
    case .done: return Data([8])
    case .failed(let reason): return Data([9]) + Data(reason.utf8)
    case .cancelled: return Data([10])
    case .offer(let id): return Data([11]) + number(id)
    case .request(let id): return Data([12]) + number(id)
    case .expired(let id): return Data([13]) + number(id)
    case .paste(let id, let total, let label):
      return Data([14]) + number(id) + number(total) + Data(label.utf8)
    }
  }

  init(_ record: Data) throws {
    guard let type = record.first else { throw Fault.invalid }
    var rest = record.dropFirst()
    func take(_ count: Int) throws -> Data {
      guard rest.count >= count else { throw Fault.invalid }
      defer { rest = rest.dropFirst(count) }
      return Data(rest.prefix(count))
    }
    func number<T: FixedWidthInteger>(_: T.Type) throws -> T {
      T(bigEndian: try take(MemoryLayout<T>.size).withUnsafeBytes { $0.loadUnaligned(as: T.self) })
    }
    func text(_ bytes: Data) throws -> String {
      guard let string = String(data: bytes, encoding: .utf8) else { throw Fault.invalid }
      return string
    }
    switch type {
    case 1: self = .begin(total: try number(UInt64.self), label: try text(rest))
    case 2: self = .folder(path: try text(rest))
    case 3:
      let size = try number(UInt64.self)
      let modified = try number(Int64.self)
      let executable = try take(1) == Data([1])
      self = .file(path: try text(rest), size: size, modified: modified, executable: executable)
    case 4:
      let path = try text(take(Int(number(UInt16.self))))
      self = .link(path: path, target: try text(rest))
    case 5: self = .data(Data(rest))
    case 6: self = .end
    case 7: self = .cancel
    case 8: self = .done
    case 9: self = .failed(try text(rest))
    case 10: self = .cancelled
    case 11...13:
      let id = try number(UInt64.self)
      guard rest.isEmpty, id != 0 || type == 11 else { throw Fault.invalid }
      self = type == 11 ? .offer(id) : type == 12 ? .request(id) : .expired(id)
    case 14:
      let id = try number(UInt64.self)
      guard id != 0 else { throw Fault.invalid }
      self = .paste(id, total: try number(UInt64.self), label: try text(rest))
    case 16:
      let point = CGPoint(x: Double(bitPattern: try number(UInt64.self)),
                          y: Double(bitPattern: try number(UInt64.self)))
      guard Self.normalized(point) else { throw Fault.invalid }
      self = .drop(point, total: try number(UInt64.self), label: try text(rest))
    default: throw Fault.invalid
    }
  }

  // Names come from the other computer. They may only point below the staging
  // folder, and never through "..".
  static func safe(_ path: String) -> Bool {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    return !path.utf8.contains(0) && path.utf8.count <= 4096
      && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
  }
}

struct TransferError: LocalizedError, Equatable {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
  static func posix(_ name: String) -> TransferError {
    TransferError("\(name): \(String(cString: strerror(errno)))")
  }
}

// "photo.jpg", "photo 2.jpg", "photo 3.jpg"
func numbered(_ name: String, _ attempt: Int) -> String {
  guard attempt > 1 else { return name }
  let ext = (name as NSString).pathExtension
  return ext.isEmpty ? "\(name) \(attempt)" : "\((name as NSString).deletingPathExtension) \(attempt).\(ext)"
}

// Everything to send, listed before the first byte so the other computer can
// check its free space.
struct TransferManifest {
  struct Item {
    let source: URL
    let record: TransferRecord
    private let identity: (device: dev_t, inode: ino_t, modified: timespec, changed: timespec)?

    fileprivate init(source: URL, record: TransferRecord, file: stat? = nil) {
      self.source = source
      self.record = record
      identity = file.map { ($0.st_dev, $0.st_ino, $0.st_mtimespec, $0.st_ctimespec) }
    }

    func openFile() throws -> FileHandle {
      guard case .file(let path, let size, _, _) = record, let identity else { throw Fault.invalid }
      // The path may now name a symlink or a pipe. Never follow the former or
      // wait for a writer on the latter before checking the actual descriptor.
      let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
      guard fd >= 0 else { throw TransferError("Couldn’t read \(path).") }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_dev == identity.device, info.st_ino == identity.inode, info.st_size == size,
        info.st_mtimespec.tv_sec == identity.modified.tv_sec, info.st_mtimespec.tv_nsec == identity.modified.tv_nsec,
        info.st_ctimespec.tv_sec == identity.changed.tv_sec, info.st_ctimespec.tv_nsec == identity.changed.tv_nsec
      else {
        close(fd)
        throw TransferError("\(path) changed while it was being sent.")
      }
      return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
  }
  private(set) var items = [Item]()
  private(set) var total: UInt64 = 0
  let label: String

  init(_ urls: [URL], check: () throws -> Void = {}) throws {
    guard let first = urls.first else { throw TransferError("Nothing to send.") }
    label = urls.count == 1 ? first.lastPathComponent : "\(urls.count) items"
    var used = Set<String>()
    for url in urls {
      // Finder can hand over decomposed accents, which Linux shows as separate characters.
      let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
      // Follow a link the user picked. Links inside folders stay links.
      let source = url.resolvingSymlinksInPath()
      var attempt = 1
      while !used.insert(numbered(name, attempt).lowercased()).inserted { attempt += 1 }
      try add(source, as: numbered(name, attempt), check: check)
    }
  }

  private mutating func add(_ url: URL, as path: String, check: () throws -> Void) throws {
    try check()
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw TransferError.posix(url.lastPathComponent) }
    switch info.st_mode & S_IFMT {
    case S_IFDIR:
      items.append(Item(source: url, record: .folder(path: path)))
      for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
        try add(url.appendingPathComponent(name), as: path + "/" + name.precomposedStringWithCanonicalMapping, check: check)
      }
    case S_IFREG:
      let size = UInt64(info.st_size)
      total += size
      items.append(Item(source: url, record: .file(
        path: path, size: size, modified: Int64(info.st_mtimespec.tv_sec),
        executable: info.st_mode & S_IXUSR != 0), file: info))
    case S_IFLNK:
      let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
      items.append(Item(source: url, record: .link(path: path, target: target)))
    default: break  // Sockets, pipes and devices have no contents to copy.
    }
  }
}

// Keep a private receipt for each staging directory, not a wildcard cleanup
// rule for Downloads or for a user-selected folder. The exclusive lock lasts
// until cleanup or process exit, including when another copy of the app runs.
final class TransferStaging {
  private struct Entry: Codable, Equatable {
    let path: String
    let device: dev_t
    let inode: ino_t
    let created: Int
    let nanos: Int

    init(_ url: URL) throws {
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        info.st_uid == getuid() else { throw TransferError("Can’t verify the incoming folder.") }
      path = url.path
      device = info.st_dev
      inode = info.st_ino
      created = info.st_birthtimespec.tv_sec
      nanos = info.st_birthtimespec.tv_nsec
    }
  }

  private let entry: Entry
  private let receipt: URL
  private let lock: FileHandle

  init(_ folder: URL, journal: URL) throws {
    entry = try Entry(folder)
    try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    receipt = journal.appendingPathComponent(folder.lastPathComponent)
    let fd = open(receipt.path, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw TransferError("Can’t track the incoming folder.") }
    lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try lock.write(contentsOf: JSONEncoder().encode(entry))
  }

  func remove() { Self.remove(entry, receipt) }

  private static func remove(_ entry: Entry, _ receipt: URL) {
    let folder = URL(fileURLWithPath: entry.path)
    guard folder.lastPathComponent == receipt.lastPathComponent,
      (try? Entry(folder)) == entry else { return }
    do {
      try FileManager.default.removeItem(at: folder)
      try FileManager.default.removeItem(at: receipt)
    } catch {} // Retry at the next launch if a volume is temporarily unavailable.
  }

  static func recover(in journal: URL) {
    guard let records = try? FileManager.default.contentsOfDirectory(at: journal,
      includingPropertiesForKeys: nil) else { return }
    for receipt in records where receipt.lastPathComponent.hasPrefix(TransferReceiver.staging + "-") {
      let fd = open(receipt.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { continue }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? file.close() }
      guard let data = try? file.read(upToCount: 16_384),
        let entry = try? JSONDecoder().decode(Entry.self, from: data) else { continue }
      remove(entry, receipt)
    }
  }
}

final class TransferReceiver {
  static let staging = ".tidalock-incoming"
  private enum State { case idle, receiving, discarding }
  private let folder: URL
  private let staged: URL
  private var state = State.idle
  private var output: FileHandle?
  private var current: (path: String, modified: Int64)?
  private var left: UInt64 = 0
  private var links = [(path: String, target: String)]()
  private var top = [String]()
  private(set) var label = ""
  private(set) var total: UInt64 = 0
  private(set) var received: UInt64 = 0
  private(set) var localFailure: String?
  private var claimed: UInt64 = 0
  var active: Bool { state == .receiving }
  var idle: Bool { state == .idle }

  private let targeted: Bool

  private let journal: URL?
  private var lease: TransferStaging?

  init(_ folder: URL, targeted: Bool = false, journal: URL? = nil) {
    self.journal = journal
    self.targeted = targeted
    self.folder = folder
    staged = folder.appendingPathComponent(Self.staging + "-" + UUID().uuidString)
  }

  // Local problems, such as a full disk, are reported to the sender and the
  // rest of the batch is skipped. A malformed record throws and closes the channel.
  func handle(_ record: TransferRecord, cancelled: Bool = false) throws -> (reply: TransferRecord, saved: [URL])? {
    if state == .discarding {
      switch record {
      case .end, .cancel: state = .idle
      case .begin, .drop, .done, .failed, .cancelled: throw Fault.invalid
      default: break
      }
      return nil
    }
    do {
      // A pending paste can be cancelled even before its begin record.
      if cancelled { throw TransferError("Cancelled on the other computer.") }
      if record == .cancel, state == .receiving {
        abort()
        return (.cancelled, [])
      }
      return try step(record).map { (.done, $0) }
    } catch let fault as Fault {
      abort()
      throw fault
    } catch {
      abort()
      if record != .end && record != .cancel { state = .discarding }
      // Foundation errors can name the locally resolved Finder folder.
      localFailure = error.localizedDescription
      let reason = targeted && !cancelled ? "Couldn’t save files on the other Mac." : error.localizedDescription
      return (.failed(reason), [])
    }
  }

  // Also covers a lost connection. Nothing partial is left behind.
  func abort() {
    try? output?.close()
    output = nil
    current = nil
    if state == .receiving { removeStaging() }
    state = .idle
  }

  private func removeStaging() {
    if let lease { lease.remove() } else { try? FileManager.default.removeItem(at: staged) }
    lease = nil
  }

  private func step(_ record: TransferRecord) throws -> [URL]? {
    if case .begin(let total, let label) = record {
      guard state == .idle else { throw Fault.invalid }
      self.total = total
      self.label = label
      received = 0
      claimed = 0
      left = 0
      links = []
      top = []
      let files = FileManager.default
      if !targeted { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
      // A chosen folder may already contain a user-owned .tidalock-incoming.
      try files.createDirectory(at: staged, withIntermediateDirectories: false,
                                attributes: [.posixPermissions: 0o700])
      state = .receiving
      if let journal { lease = try TransferStaging(staged, journal: journal) }
      let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage ?? .max
      // Some network volumes report zero. Let the write fail there instead.
      if free > 0 && total > UInt64(free) { throw TransferError("Not enough free space on the other computer.") }
      return nil
    }
    guard state == .receiving else { throw Fault.invalid }
    if case .data(let bytes) = record {
      guard let output, !bytes.isEmpty, UInt64(bytes.count) <= left else { throw Fault.invalid }
      try output.write(contentsOf: bytes)
      left -= UInt64(bytes.count)
      received += UInt64(bytes.count)
      if left == 0 { try finishFile() }
      return nil
    }
    // Every other record needs the previous file to be complete.
    guard output == nil else { throw Fault.invalid }
    switch record {
    case .folder(let path):
      guard mkdir(try destination(path), 0o777) == 0 else { throw TransferError.posix(path) }
    case .file(let path, let size, let modified, let executable):
      // The free space check relied on the announced total.
      guard size <= total - claimed else { throw Fault.invalid }
      claimed += size
      let mode: mode_t = executable ? 0o777 : 0o666
      // Never replaces a file, including names that differ only in case.
      let fd = open(try destination(path), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
      guard fd >= 0 else { throw TransferError.posix(path) }
      output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      current = (path, modified)
      left = size
      if size == 0 { try finishFile() }
    case .link(let path, let target):
      guard !target.isEmpty, !target.utf8.contains(0) else { throw Fault.invalid }
      _ = try destination(path)
      links.append((path, target))
    case .end: return try finish()
    default: throw Fault.invalid
    }
    return nil
  }

  private func destination(_ path: String) throws -> String {
    guard TransferRecord.safe(path) else { throw Fault.invalid }
    if !path.contains("/") { top.append(path) }
    return staged.path + "/" + path
  }

  private func finishFile() throws {
    guard let output, let current else { return }
    var times = [timeval(tv_sec: Int(current.modified), tv_usec: 0), timeval(tv_sec: Int(current.modified), tv_usec: 0)]
    futimes(output.fileDescriptor, &times)
    try output.close()
    self.output = nil
    self.current = nil
    quarantine(staged.appendingPathComponent(current.path))
  }

  // Let Gatekeeper check apps and scripts, as it does for any download.
  private func quarantine(_ item: URL) {
    var url = item
    var values = URLResourceValues()
    values.quarantineProperties = [
      kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
      kLSQuarantineAgentNameKey as String: "Tidalock",
    ]
    try? url.setResourceValues(values)
  }

  private func finish() throws -> [URL] {
    // Links are created last, so no file can be written through one. A link
    // can't be placed through an earlier link either.
    for link in links {
      var parent = staged.path
      for part in link.path.split(separator: "/").dropLast() {
        parent += "/" + part
        var info = stat()
        guard lstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Fault.invalid }
      }
      guard symlink(link.target, staged.path + "/" + link.path) == 0 else { throw TransferError.posix(link.path) }
    }
    var saved = [URL]()
    for name in top {
      let from = staged.appendingPathComponent(name)
      if links.allSatisfy({ $0.path != name }) { quarantine(from) }
      var attempt = 1
      while true {
        let to = folder.appendingPathComponent(numbered(name, attempt))
        // Fails instead of replacing something that appeared meanwhile.
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 {
          saved.append(to)
          break
        }
        guard errno == EEXIST, attempt < 10_000 else { throw TransferError.posix(name) }
        attempt += 1
      }
    }
    removeStaging()
    state = .idle
    return saved
  }
}

// Owns one open file channel. All records leave through a single writer, and
// the reader only queues its replies. Otherwise two computers sending at once
// could each wait for the other to read.
final class FileTransfer {
  struct Activity: Equatable {
    var label: String
    var done: UInt64 = 0
    var total: UInt64 = 0
    var percent: Int { total == 0 ? 0 : Int(min(1, Double(done) / Double(total)) * 100) }
  }
  enum Outcome: Equatable {
    case sent(String), received(String, [URL]), failed(String, sending: Bool), cancelled
  }

  private let state = NSCondition()
  private struct Drop {
    let point: CGPoint
    let at: TimeInterval
  }
  private var jobs = [(urls: [URL], drop: Drop?)]()
  private var offered: (id: UInt64, read: () -> [URL]?)?
  private var requested: UInt64?
  private var remote: UInt64?
  private var pending: (id: UInt64, folder: URL, cancelled: Bool)?
  private var replies = [TransferRecord]()
  private var fileSourceEnabled = false
  private var answer: TransferRecord?
  private var awaitingAnswer = false
  private var closed = false
  private var cancelSending = false
  private var sendingPaste = false
  private var cancelReceiving = false
  private var _outgoing: Activity?
  private var _incoming: Activity?
  // Called on a background queue.
  private let finished: (Outcome) -> Void

  var outgoing: Activity? { state.withLock { _outgoing } }
  var incoming: Activity? { state.withLock { _incoming } }
  var availableCopy: UInt64? { state.withLock { closed || pending != nil ? nil : remote } }
  var awaitingPaste: Bool { state.withLock { pending != nil } }

  // Before run, only for Linux peers advertising fileSource when both
  // sharing settings allow it. Older peers reject the opt-in byte.
  func enableFileSource() {
    state.withLock { fileSourceEnabled = true }
  }

  // Only publish a capability. Resolve the current Finder selection on the
  // writer, after a matching request, never while holding the channel lock.
  func offer(_ read: (() -> [URL]?)?) {
    state.withLock {
      guard !closed, read != nil || offered != nil else { return }
      offered = read.map { (UInt64.random(in: 1 ... .max), $0) }
      replies.append(.offer(offered?.id ?? 0))
      state.broadcast()
    }
  }

  // A new clipboard selection retires the offer, not an accepted transfer.
  // Turning sharing off also withdraws consent for a paste already in flight.
  func revokeCopies() {
    state.withLock {
      if sendingPaste { cancelSending = true }
      if offered != nil {
        offered = nil
        replies.append(.offer(0))
        state.broadcast()
      }
    }
  }

  func paste(_ id: UInt64, into folder: URL) -> Bool {
    state.withLock {
      guard !closed, remote == id, pending == nil, folder.isFileURL else { return false }
      pending = (id, folder, false)
      replies.append(.request(id))
      state.broadcast()
      return true
    }
  }

  init(finished: @escaping (Outcome) -> Void) { self.finished = finished }

  func send(_ urls: [URL], drop: CGPoint? = nil, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    state.withLock {
      guard !closed, !urls.isEmpty else { return }
      // Never queue a coordinate behind an earlier send. The Finder window
      // under it may have changed by the time the writer becomes available.
      let idle = jobs.isEmpty && _outgoing == nil && requested == nil
      let target = drop.flatMap { idle && TransferRecord.normalized($0) ? Drop(point: $0, at: time) : nil }
      jobs.append((urls, target))
      state.broadcast()
    }
  }

  func cancel() {
    state.withLock {
      jobs.removeAll()
      if let requested {
        replies.append(.expired(requested))
        self.requested = nil
      }
      cancelSending = _outgoing != nil
      cancelReceiving = _incoming != nil
      pending?.cancelled = true
      state.broadcast()
    }
  }

  // Blocks until the channel closes.
  func run(_ session: Session, folder: URL, journal: URL? = nil,
           resolveDrop: (CGPoint) -> URL? = { _ in nil }) throws {
    // A slow disk on the other end can pause a large file for a while.
    try session.wire.writeTimeout(seconds: 60)
    var receiver = TransferReceiver(folder)
    let writer = DispatchGroup()
    DispatchQueue(label: "files.send", qos: .utility).async(group: writer) {
      do { try self.write(session) } catch { session.wire.stop() }
    }
    defer {
      let (sending, receiving) = state.withLock { () -> (Bool, Bool) in
        closed = true
        state.broadcast()
        let receiving = _incoming != nil || pending != nil
        pending = nil
        offered = nil
        return (_outgoing != nil || !jobs.isEmpty, receiving)
      }
      session.wire.stop()
      writer.wait()
      receiver.abort()
      state.withLock {
        _outgoing = nil
        _incoming = nil
      }
      if sending || receiving {
        finished(.failed("The connection was lost. Send the files again.", sending: sending))
      }
    }
    while true {
      let record = try TransferRecord(session.receive(limit: TransferRecord.limit))
      switch record {
      case .offer(let id):
        state.withLock { remote = id == 0 ? nil : id }
      case .request(let id):
        try state.withLock {
          guard requested == nil else { throw Fault.invalid }
          requested = id
          state.broadcast()
        }
      case .expired(let id):
        let cancelled = try state.withLock { () throws -> Bool in
          guard let pending, pending.id == id else { throw Fault.invalid }
          self.pending = nil
          if remote == id { remote = nil }
          return pending.cancelled
        }
        finished(cancelled ? .cancelled : .failed("Copy the files again on the other computer.", sending: false))
      case .paste(let id, let total, let label):
        // An ordinary Send already in flight must still go to Downloads.
        guard receiver.idle else { throw Fault.invalid }
        let destination = try state.withLock { () throws -> URL in
          guard let pending, pending.id == id else { throw Fault.invalid }
          self.pending = nil
          cancelReceiving = pending.cancelled
          return pending.folder
        }
        receiver = TransferReceiver(destination, targeted: true, journal: journal)
        try receive(.begin(total: total, label: label), with: receiver)
      case .drop(let point, let total, let label):
        guard receiver.idle else { throw Fault.invalid }
        receiver = TransferReceiver(resolveDrop(point) ?? folder, targeted: true, journal: journal)
        try receive(.begin(total: total, label: label), with: receiver)
      case .begin:
        guard receiver.idle else { throw Fault.invalid }
        receiver = TransferReceiver(folder, journal: journal)
        try receive(record, with: receiver)
      case .done, .failed, .cancelled:
        try state.withLock {
          guard awaitingAnswer else { throw Fault.invalid }
          awaitingAnswer = false
          answer = record
          state.broadcast()
        }
      default: try receive(record, with: receiver)
      }
    }
  }

  private func receive(_ record: TransferRecord, with receiver: TransferReceiver) throws {
    let label = receiver.label
    let cancelled = state.withLock { cancelReceiving }
    let result = try receiver.handle(record, cancelled: cancelled)
    state.withLock {
      _incoming = receiver.active
        ? Activity(label: receiver.label, done: receiver.received, total: receiver.total) : nil
      if !receiver.active { cancelReceiving = false }
      if let result {
        replies.append(result.reply)
        state.broadcast()
      }
    }
    switch result?.reply {
    case .done: finished(.received(label, result?.saved ?? []))
    case .failed(let reason): finished(cancelled ? .cancelled : .failed(receiver.localFailure ?? reason, sending: false))
    case .cancelled: finished(.cancelled)
    default: break
    }
  }

  private func write(_ session: Session) throws {
    if state.withLock({ fileSourceEnabled }) { try session.send(Data([15])) }
    while true {
      state.lock()
      while !closed && replies.isEmpty && jobs.isEmpty && requested == nil { state.wait() }
      if closed { state.unlock(); return }
      if !replies.isEmpty {
        state.unlock()
        try flush(session)
        continue
      }
      let id = requested
      requested = nil
      let read = offered?.id == id ? offered?.read : nil
      let job = id == nil ? jobs.removeFirst() : nil
      answer = nil
      cancelSending = false
      sendingPaste = id != nil
      let label = job.map { $0.urls.count == 1 ? $0.urls[0].lastPathComponent : "\($0.urls.count) items" }
      _outgoing = Activity(label: label ?? "copied files")
      state.unlock()
      guard let urls = job?.urls ?? read?(), !urls.isEmpty,
        id == nil || state.withLock({ offered?.id == id && !closed }) else {
        state.withLock { _outgoing = nil }
        if let id { try session.send(TransferRecord.expired(id).encoded) }
        continue
      }
      // Keep this Mac from idling to sleep during a long copy.
      let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .idleSystemSleepDisabled], reason: "Sending files")
      defer { ProcessInfo.processInfo.endActivity(activity) }
      let outcome = try deliver(urls, session, paste: id, drop: job?.drop)
      state.withLock { _outgoing = nil }
      if let outcome { finished(outcome) }
    }
  }

  private func flush(_ session: Session) throws {
    while true {
      let reply = state.withLock { replies.isEmpty ? nil : replies.removeFirst() }
      guard let reply else { return }
      try session.send(reply.encoded)
    }
  }

  private struct Cancelled: Error {}
  private struct Rejected: Error {}

  // Nil if the channel closed first. The reader reports that.
  private func deliver(_ urls: [URL], _ session: Session, paste: UInt64?, drop: Drop?) throws -> Outcome? {
    var begun = false
    func check() throws {
      try state.withLock {
        if closed { throw Fault.closed }
        if answer != nil { throw Rejected() }
        if cancelSending || (!begun && paste != nil && offered?.id != paste) { throw Cancelled() }
      }
    }
    var label = ""
    do {
      let manifest = try TransferManifest(urls, check: check)
      try check()
      label = manifest.label
      state.withLock {
        _outgoing = Activity(label: label, total: manifest.total)
        awaitingAnswer = true
      }
      begun = true
      // A slow enumeration is no longer a live drop. Use ordinary Downloads
      // rather than guessing which folder now occupies the same coordinates.
      let point = drop.flatMap { ProcessInfo.processInfo.systemUptime - $0.at < 0.15 ? $0.point : nil }
      let start = paste.map { TransferRecord.paste($0, total: manifest.total, label: label) }
        ?? point.map { TransferRecord.drop($0, total: manifest.total, label: label) }
        ?? .begin(total: manifest.total, label: label)
      try session.send(start.encoded)
      for item in manifest.items {
        try flush(session)
        try check()
        guard case .file(let path, let size, _, _) = item.record else {
          try session.send(item.record.encoded)
          continue
        }
        let file = try item.openFile()
        defer { try? file.close() }
        try session.send(item.record.encoded)
        var left = size
        while left > 0 {
          try flush(session)
          try check()
          let sent = try autoreleasepool { () -> Int in
            let want = Int(min(left, UInt64(TransferRecord.chunk)))
            guard let bytes = try file.read(upToCount: want), !bytes.isEmpty else {
              throw TransferError("\(path) changed while it was being sent.")
            }
            try session.send(TransferRecord.data(bytes).encoded)
            return bytes.count
          }
          left -= UInt64(sent)
          state.withLock { _outgoing?.done += UInt64(sent) }
        }
      }
      try check()
      try session.send(TransferRecord.end.encoded)
      return try reply(session, label: label)
    } catch is Rejected {
      // The receiver has already replied. This ends the batch.
      try session.send(TransferRecord.cancel.encoded)
      return outcome(label: label)
    } catch is Cancelled {
      if let paste, !begun { try session.send(TransferRecord.expired(paste).encoded) }
      return try abandon(session, begun: begun, .cancelled)
    } catch let error as Fault {
      throw error
    } catch {
      if let paste, !begun { try session.send(TransferRecord.expired(paste).encoded) }
      return try abandon(session, begun: begun, .failed(error.localizedDescription, sending: true))
    }
  }

  private func abandon(_ session: Session, begun: Bool, _ outcome: Outcome) throws -> Outcome? {
    if begun {
      try session.send(TransferRecord.cancel.encoded)
      guard try reply(session, label: "") != nil else { return nil }
    }
    return outcome
  }

  private func reply(_ session: Session, label: String) throws -> Outcome? {
    while true {
      try flush(session)
      state.lock()
      while !closed && answer == nil && replies.isEmpty { state.wait() }
      let finished = answer != nil
      let stop = closed
      state.unlock()
      if finished { return outcome(label: label) }
      if stop { return nil }
    }
  }

  private func outcome(label: String) -> Outcome {
    if case .failed(let reason) = state.withLock({ answer }) { return .failed(reason, sending: true) }
    return .sent(label)
  }
}
