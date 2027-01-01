import CryptoKit
import Darwin
import Foundation

private final class End {
  let transfer: FileTransfer
  private let outcomes = NSCondition()
  private var queue = [FileTransfer.Outcome]()
  init() {
    var deliver: (FileTransfer.Outcome) -> Void = { _ in }
    transfer = FileTransfer { deliver($0) }
    deliver = { [unowned self] outcome in
      outcomes.withLock {
        queue.append(outcome)
        outcomes.signal()
      }
    }
  }
  func next() -> FileTransfer.Outcome {
    outcomes.lock()
    defer { outcomes.unlock() }
    while queue.isEmpty {
      precondition(outcomes.wait(until: Date().addingTimeInterval(60)), "No transfer outcome")
    }
    return queue.removeFirst()
  }
  func waitUntil(_ test: (FileTransfer) -> Bool) {
    for _ in 0..<20_000 {
      if test(transfer) { return }
      usleep(500)
    }
    fatalError("Transfer never reached the expected state")
  }
}

func transferTests() throws {
  let files = FileManager.default
  let root = files.temporaryDirectory.appendingPathComponent("tidalock-tests-\(UUID().uuidString)")
  defer { try? files.removeItem(at: root) }
  let source = root.appendingPathComponent("source")
  let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
  for folder in [source, left, right] {
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
  }
  func write(_ name: String, _ data: Data) throws -> URL {
    let url = source.appendingPathComponent(name)
    try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    return url
  }
  func contents(_ folder: URL) throws -> [String] {
    try files.contentsOfDirectory(atPath: folder.path).sorted()
  }

  // Record encoding and the names a sender may use.
  let records: [TransferRecord] = [
    .begin(total: 1 << 40, label: "é"), .folder(path: "a"),
    .drop(CGPoint(x: 0, y: 1), total: 1 << 40, label: "é"),
    .file(path: "a/b", size: 5, modified: -3, executable: true), .link(path: "a/l", target: "../b"),
    .data(Data([0, 1])), .end, .cancel, .done, .failed("full"), .cancelled,
    .offer(0), .offer(.max), .request(1), .expired(2), .paste(3, total: 258, label: "é"),
  ]
  for record in records {
    let decoded = try TransferRecord(record.encoded)
    precondition(decoded == record)
  }
  for bytes in [[], [0], [1, 0], [3, 0, 0], [4, 0, 9, 65], [2, 0xff], [11]] as [[UInt8]] {
    rejects { _ = try TransferRecord(Data(bytes)) }
  }
  for bytes in [Data([11]) + Data(count: 9), Data([12]) + Data(count: 8),
                Data([13]), Data([14]) + Data(count: 16)] {
    rejects { _ = try TransferRecord(bytes) }
  }
  let point = CGPoint(x: 0.25, y: 0.75)
  let header = TransferRecord.drop(point, total: 42, label: "x").encoded
  precondition(header.first == 16 && header.count == 26 && header.last == 120)
  for length in 1..<25 { rejects { _ = try TransferRecord(header.prefix(length)) } }
  rejects { _ = try TransferRecord(header.dropLast() + Data([0xff])) }
  for bad in [CGFloat.nan, .infinity, -.infinity, -0.01, 1.01] {
    for p in [CGPoint(x: bad, y: 0), CGPoint(x: 1, y: bad)] {
      rejects { _ = try TransferRecord(TransferRecord.drop(p, total: 0, label: "").encoded) }
    }
  }
  for path in ["", "/etc/passwd", "../x", "a/../../x", "a//b", "a/", ".", "a/.", "a\0b"] {
    precondition(!TransferRecord.safe(path))
    let receiver = TransferReceiver(left)
    _ = try receiver.handle(.begin(total: 0, label: ""))
    rejects { _ = try receiver.handle(.file(path: path, size: 0, modified: 0, executable: false)) }
  }
  precondition(TransferRecord.safe("..a/b..") && TransferRecord.safe("a/...") && TransferRecord.safe("a:b"))

  // A link can't redirect a file or another link outside the staging folder.
  func attack(_ steps: [TransferRecord]) throws {
    let receiver = TransferReceiver(left)
    _ = try receiver.handle(.begin(total: 10, label: ""))
    for step in steps {
      if let result = try receiver.handle(step), case .failed = result.reply { return }
    }
    fatalError("Accepted an escaping link")
  }
  rejects {
    try attack([.link(path: "l", target: root.path), .link(path: "l/escaped", target: "x"), .end])
    throw Fault.invalid
  }
  try attack([.link(path: "l", target: root.path), .folder(path: "l"), .end])
  try attack([.link(path: "l", target: root.path),
              .file(path: "l/escaped", size: 0, modified: 0, executable: false), .end])
  // More data than announced, or than fits on the disk.
  let greedy = TransferReceiver(left)
  _ = try greedy.handle(.begin(total: 4, label: ""))
  rejects { _ = try greedy.handle(.file(path: "a", size: 5, modified: 0, executable: false)) }
  let full = TransferReceiver(left)
  let refused = try full.handle(.begin(total: .max, label: ""))
  precondition(refused?.reply == .failed("Not enough free space on the other computer."))
  let ignored = try full.handle(.file(path: "a", size: 1, modified: 0, executable: false))
  precondition(ignored == nil)
  _ = try full.handle(.cancel)
  _ = try full.handle(.begin(total: 0, label: ""))
  _ = try full.handle(.cancel)
  var remaining = try contents(left)
  precondition(remaining.isEmpty && !files.fileExists(atPath: root.appendingPathComponent("escaped").path))
  print("PASS transfer records, unsafe names, escaping links, size claims and free space")

  // A picked symlink follows its target, but a later substitution at the
  // resolved path must never change which file we send.
  let original = try write("original", Data([1]))
  let picked = source.appendingPathComponent("picked-link")
  try files.createSymbolicLink(at: picked, withDestinationURL: original)
  let listed = try TransferManifest([picked]).items[0]
  guard case .file("picked-link", 1, _, _) = listed.record else { fatalError("Didn't follow picked link") }
  let opened = try listed.openFile()
  let bytes = try opened.readToEnd()
  try opened.close()
  precondition(bytes == Data([1]))
  let moved = source.appendingPathComponent("moved")
  try files.moveItem(at: original, to: moved)
  _ = try write("original", Data([2]))
  rejects { try listed.openFile().close() }
  try files.removeItem(at: original)
  try files.createSymbolicLink(at: original, withDestinationURL: moved)
  rejects { try listed.openFile().close() }
  try files.removeItem(at: original)
  precondition(mkfifo(original.path, 0o600) == 0)
  let checked = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    rejects { try listed.openFile().close() }
    checked.signal()
  }
  precondition(checked.wait(timeout: .now() + 5) == .success, "Blocked opening substituted FIFO")
  print("PASS picked symlink and rejection of replacement file, symlink and FIFO")

  let first = Curve25519.KeyAgreement.PrivateKey(), second = Curve25519.KeyAgreement.PrivateKey()
  // A queued offer marks the end of setup, so the default case doesn't
  // need a timeout to prove that no opt-in was sent.
  for enabled in [false, true] {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let local = Wire(fd: fds[0]), peer = Wire(fd: fds[1])
    let transfer = FileTransfer { _ in }
    if enabled { transfer.enableFileSource() }
    transfer.offer { nil }
    let worker = DispatchGroup()
    DispatchQueue.global().async(group: worker) {
      let session = try! Session(local, identity: first, peer: second.publicKey.rawRepresentation, host: true)
      try? transfer.run(session, folder: left)
    }
    defer {
      peer.stop()
      precondition(worker.wait(timeout: .now() + 5) == .success)
    }
    let session = try Session(peer, identity: second, peer: first.publicKey.rawRepresentation, host: false)
    try peer.readTimeout(milliseconds: 5000)
    if enabled {
      let optIn = try session.receive(limit: 1, allowIdle: false)
      precondition(optIn == Data([15]))
    }
    guard case .offer = try TransferRecord(session.receive(limit: 9, allowIdle: false)) else {
      fatalError("Expected queued offer")
    }
  }
  print("PASS file source opt-in precedes queued records only when enabled")
  let journal = root.appendingPathComponent("incoming-journal")
  do {
    let abandoned = root.appendingPathComponent(TransferReceiver.staging + "-abandoned")
    let unrelated = root.appendingPathComponent(TransferReceiver.staging + "-unrelated")
    let replaced = root.appendingPathComponent(TransferReceiver.staging + "-replaced")
    for dir in [abandoned, unrelated, replaced] {
      try files.createDirectory(at: dir, withIntermediateDirectories: false)
    }
    try Data([1, 2, 3]).write(to: abandoned.appendingPathComponent("partial"))
    let active = try TransferStaging(abandoned, journal: journal)
    withExtendedLifetime(active) { TransferStaging.recover(in: journal) }
    precondition(files.fileExists(atPath: abandoned.path))
    _ = try TransferStaging(replaced, journal: journal)
    try files.moveItem(at: replaced, to: root.appendingPathComponent("moved"))
    try files.createDirectory(at: replaced, withIntermediateDirectories: false)
    precondition(files.fileExists(atPath: unrelated.path))
  }
  TransferStaging.recover(in: journal)
  precondition(!files.fileExists(atPath: root.path + "/.tidalock-incoming-abandoned"))
  precondition(files.fileExists(atPath: root.path + "/.tidalock-incoming-unrelated"))
  precondition(files.fileExists(atPath: root.path + "/.tidalock-incoming-replaced"))
  print("PASS recover abandoned transfers only, preserving active and unrelated folders")

  func connect(resolve: @escaping (CGPoint) -> URL? = { _ in nil }) throws -> (End, End, Wire, DispatchGroup) {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let wires = fds.map(Wire.init(fd:))
    let ends = [End(), End()]
    let group = DispatchGroup()
    for i in 0..<2 {
      DispatchQueue.global().async(group: group) {
        let session = try! Session(
          wires[i], identity: [first, second][i],
          peer: [second, first][i].publicKey.rawRepresentation, host: i == 0)
        try? ends[i].transfer.run(session, folder: [left, right][i], journal: journal, resolveDrop: resolve)
      }
    }
    return (ends[0], ends[1], wires[0], group)
  }
  do {
    let finder = root.appendingPathComponent("private-destination")
    let missing = root.appendingPathComponent("private-missing")
    try files.createDirectory(at: finder, withIntermediateDirectories: false)
    let (sender, recipient, channel, workers) = try connect { hit in
      if hit == point { return finder }
      if hit == .zero { return missing } // disappeared after resolution
      return nil
    }
    defer {
      channel.stop()
      precondition(workers.wait(timeout: .now() + 5) == .success)
    }
    let item = try write("drop.txt", Data([1]))
    for (target, expected): (CGPoint?, URL) in [
      (point, finder.appendingPathComponent("drop.txt")), (nil, right.appendingPathComponent("drop.txt")),
      (CGPoint(x: 1, y: 1), right.appendingPathComponent("drop 2.txt")),
      (point, finder.appendingPathComponent("drop 2.txt"))] {
      sender.transfer.send([item], drop: target)
      precondition(sender.next() == .sent("drop.txt"))
      precondition(recipient.next() == .received("drop.txt", [expected]))
      precondition(files.fileExists(atPath: expected.path))
    }
    sender.transfer.send([item], drop: point, at: ProcessInfo.processInfo.systemUptime - 10)
    precondition(sender.next() == .sent("drop.txt"))
    let fallback = right.appendingPathComponent("drop 3.txt")
    precondition(recipient.next() == .received("drop.txt", [fallback]))
    try files.removeItem(at: fallback)
    sender.transfer.send([item], drop: .zero)
    precondition(sender.next() == .failed("Couldn’t save files on the other Mac.", sending: true))
    guard case .failed(let reason, sending: false) = recipient.next() else { fatalError("Created vanished folder") }
    precondition(!reason.isEmpty && reason != "Couldn’t save files on the other Mac.")
    precondition(!files.fileExists(atPath: missing.path))
    try files.removeItem(at: right.appendingPathComponent("drop.txt"))
    try files.removeItem(at: right.appendingPathComponent("drop 2.txt"))
    print("PASS targeted drop isolation, Downloads fallback, no overwrite or destination disclosure")
  }
  let (a, b, wire, group) = try connect()

  let big = randomData(37 * 1024 * 1024 + 13)
  let photo = try write("photo.jpg", big)
  a.transfer.send([photo])
  let sent = a.next(), received = b.next()
  precondition(sent == .sent("photo.jpg"))
  let target = right.appendingPathComponent("photo.jpg")
  precondition(received == .received("photo.jpg", [target]))
  let copied = try Data(contentsOf: target)
  precondition(copied == big)
  let quarantine = try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
  precondition(quarantine?[kLSQuarantineAgentNameKey as String] as? String == "Tidalock")

  // An app bundle depends on its links and executable bits.
  let tool = try write("Thing.app/Contents/A/tool", Data("#!/bin/sh\n".utf8))
  try files.setAttributes([.posixPermissions: 0o755, .modificationDate: Date(timeIntervalSince1970: 1e9)],
                          ofItemAtPath: tool.path)
  let app = source.appendingPathComponent("Thing.app")
  try files.createSymbolicLink(atPath: app.path + "/Contents/Current", withDestinationPath: "A")
  try files.createDirectory(at: app.appendingPathComponent("Empty"), withIntermediateDirectories: true)
  _ = try write("Thing.app/zero", Data())
  let other = try write("nested/photo.jpg", Data("other".utf8))
  // Both ends send at once, with several items and names that already exist.
  a.transfer.send([app, photo, other])
  b.transfer.send([photo, app])
  for end in [a, b] {
    let results = [end.next(), end.next()]
    precondition(results.contains { if case .sent = $0 { return true } else { return false } })
    precondition(results.contains { if case .received = $0 { return true } else { return false } })
  }
  remaining = try contents(right)
  precondition(remaining == ["Thing.app", "photo 2 2.jpg", "photo 2.jpg", "photo.jpg"], "\(remaining)")
  remaining = try contents(left)
  precondition(remaining == ["Thing.app", "photo.jpg"])
  let copy = right.appendingPathComponent("Thing.app")
  let link = try files.destinationOfSymbolicLink(atPath: copy.path + "/Contents/Current")
  precondition(link == "A" && files.isExecutableFile(atPath: copy.path + "/Contents/Current/tool"))
  precondition(!files.isExecutableFile(atPath: copy.path + "/zero"))
  let modified = try files.attributesOfItem(atPath: copy.path + "/Contents/A/tool")[.modificationDate]
  precondition(modified as? Date == Date(timeIntervalSince1970: 1e9))
  precondition(files.fileExists(atPath: copy.path + "/Empty"))
  print("PASS exact files, folders, links, permissions, dates and duplicate names in both directions")

  // Publishing an offer must not enumerate, open or transfer its files. A
  // normal Send racing a Paste is never redirected to the chosen folder.
  let destination = root.appendingPathComponent("picked")
  try files.createDirectory(at: destination, withIntermediateDirectories: true)
  let reserved = destination.appendingPathComponent(TransferReceiver.staging)
  try Data([42]).write(to: reserved)
  let reads = DispatchSemaphore(value: 0)
  a.transfer.offer { reads.signal(); return [other] }
  b.waitUntil { $0.availableCopy != nil }
  let id = b.transfer.availableCopy!
  precondition(reads.wait(timeout: .now()) == .timedOut)
  precondition(!b.transfer.paste(id &+ 1, into: destination))
  a.transfer.send([tool])
  precondition(b.transfer.paste(id, into: destination))
  for _ in 0..<2 {
    guard case .sent = a.next(), case .received = b.next() else { fatalError("Paste failed") }
  }
  precondition(reads.wait(timeout: .now()) == .success)
  let pasted = try Data(contentsOf: destination.appendingPathComponent("photo.jpg"))
  precondition(pasted == Data("other".utf8) && files.fileExists(atPath: right.path + "/tool"))
  precondition(b.transfer.paste(id, into: destination))
  precondition(a.next() == .sent("photo.jpg"))
  guard case .received = b.next() else { fatalError("Second paste failed") }
  let reservedData = try Data(contentsOf: reserved)
  precondition(reservedData == Data([42]) && files.fileExists(atPath: destination.path + "/photo 2.jpg"))
  a.transfer.offer(nil)
  b.waitUntil { $0.availableCopy == nil }
  precondition(!b.transfer.paste(id, into: destination))
  a.transfer.offer { nil }
  b.waitUntil { $0.availableCopy != nil }
  precondition(b.transfer.paste(b.transfer.availableCopy!, into: destination))
  guard case .failed(_, sending: false) = b.next() else { fatalError("Accepted stale paste") }
  let gate = DispatchSemaphore(value: 0)
  a.transfer.offer { gate.wait(); return [other] }
  b.waitUntil { $0.availableCopy != nil }
  precondition(b.transfer.paste(b.transfer.availableCopy!, into: destination))
  b.transfer.cancel()
  gate.signal()
  precondition(b.next() == .cancelled)
  guard case .failed(_, sending: true) = a.next() else { fatalError("Pending paste was not cancelled") }
  let afterCancel = try contents(destination)
  precondition(afterCancel == [TransferReceiver.staging, "photo 2.jpg", "photo.jpg"])
  print("PASS lazy paste, destination isolation, reuse, revocation, expiry and early cancellation")

  // A sparse file is large enough to interrupt without using disk space here.
  let huge = try write("huge.bin", Data())
  let handle = try FileHandle(forWritingTo: huge)
  try handle.truncate(atOffset: 20 << 30)
  try handle.close()
  let before = try contents(right)
  let previous = b.transfer.availableCopy
  a.transfer.offer { [photo] in [photo] }
  b.waitUntil { $0.availableCopy != nil && $0.availableCopy != previous }
  precondition(b.transfer.paste(b.transfer.availableCopy!, into: destination))
  b.waitUntil { ($0.incoming?.done ?? 0) > 0 }
  a.transfer.offer(nil) // A new text copy does not cancel the accepted paste.
  precondition(a.next() == .sent("photo.jpg"))
  guard case .received(_, let saved) = b.next() else { fatalError("Clipboard change stopped paste") }
  let copiedBytes = try Data(contentsOf: saved[0])
  precondition(copiedBytes == big)
  try files.removeItem(at: saved[0])
  b.waitUntil { $0.availableCopy == nil }
  a.transfer.offer { [huge] in [huge] }
  b.waitUntil { $0.availableCopy != nil }
  precondition(b.transfer.paste(b.transfer.availableCopy!, into: destination))
  b.waitUntil { ($0.incoming?.done ?? 0) > 0 }
  a.transfer.revokeCopies()
  precondition(a.next() == .cancelled && b.next() == .cancelled)
  b.waitUntil { $0.availableCopy == nil }
  let afterRevocation = try contents(destination)
  precondition(afterRevocation == afterCancel)
  let vanished = root.appendingPathComponent("vanished")
  try files.createDirectory(at: vanished, withIntermediateDirectories: false)
  let hold = DispatchSemaphore(value: 0)
  a.transfer.offer { hold.wait(); return [tool] }
  b.waitUntil { $0.availableCopy != nil }
  precondition(b.transfer.paste(b.transfer.availableCopy!, into: vanished))
  try files.removeItem(at: vanished)
  hold.signal()
  guard case .failed = b.next(), case .failed = a.next() else { fatalError("Recreated paste folder") }
  precondition(!files.fileExists(atPath: vanished.path))
  print("PASS revoked paste stops during transmission and a vanished folder stays gone")
  for canceller in [a, b] {
    a.transfer.send([huge])
    b.waitUntil { ($0.incoming?.done ?? 0) > 0 }
    canceller.transfer.cancel()
    let results = (a.next(), b.next())
    precondition(results.1 == .cancelled)
    precondition(results.0 == (canceller === a ? .cancelled
      : .failed("Cancelled on the other computer.", sending: true)))
    remaining = try contents(right)
    precondition(remaining == before)
  }
  // The channel still works, and a missing file fails without harming it.
  a.transfer.send([source.appendingPathComponent("missing")])
  guard case .failed(_, sending: true) = a.next() else { fatalError("Sent a missing file") }
  a.transfer.send([other])
  precondition(a.next() == .sent("photo.jpg"))
  guard case .received = b.next() else { fatalError("Channel stopped after a cancelled transfer") }

  a.transfer.send([huge])
  b.waitUntil { ($0.incoming?.done ?? 0) > 0 }
  wire.stop()
  let lost = (a.next(), b.next())
  precondition(lost.0 == .failed("The connection was lost. Send the files again.", sending: true))
  precondition(lost.1 == .failed("The connection was lost. Send the files again.", sending: false))
  precondition(group.wait(timeout: .now() + 5) == .success)
  let names = try contents(right)
  precondition(!names.contains(where: { $0.hasPrefix(TransferReceiver.staging) }) && !names.contains("huge.bin"))
  print("PASS cancel from either end, failed reads, reuse after failure and lost connections")
}
