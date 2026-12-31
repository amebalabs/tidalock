import CryptoKit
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
    .file(path: "a/b", size: 5, modified: -3, executable: true), .link(path: "a/l", target: "../b"),
    .data(Data([0, 1])), .end, .cancel, .done, .failed("full"), .cancelled,
  ]
  for record in records {
    let decoded = try TransferRecord(record.encoded)
    precondition(decoded == record)
  }
  for bytes in [[], [0], [1, 0], [3, 0, 0], [4, 0, 9, 65], [2, 0xff], [11]] as [[UInt8]] {
    rejects { _ = try TransferRecord(Data(bytes)) }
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

  let first = Curve25519.KeyAgreement.PrivateKey(), second = Curve25519.KeyAgreement.PrivateKey()
  func connect() throws -> (End, End, Wire, DispatchGroup) {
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
        try? ends[i].transfer.run(session, folder: [left, right][i])
      }
    }
    return (ends[0], ends[1], wires[0], group)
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

  // A sparse file is large enough to interrupt without using disk space here.
  let huge = try write("huge.bin", Data())
  let handle = try FileHandle(forWritingTo: huge)
  try handle.truncate(atOffset: 20 << 30)
  try handle.close()
  let before = try contents(right)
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
  precondition(!names.contains(TransferReceiver.staging) && !names.contains("huge.bin"))
  print("PASS cancel from either end, failed reads, reuse after failure and lost connections")
}
