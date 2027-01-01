import CryptoKit
import Darwin
import Foundation

let width = 5120
let height = 2880
let strideBytes = width * 4
let frameBytes = height * strideBytes
// SIZE precedes an independent keyframe. Both axes and the combined allocation
// are bounded before creating any decode surfaces.
struct DesktopExtent: Equatable {
  let w: Int
  let h: Int
  var pitch: Int { (w * 4 + 255) & ~255 }
  var rows: Int { (h + 63) / 64 }
  var bytes: Int { pitch * h }
  var packetLimit: Int { 4 + w * h * 4 + rows * ((w + 127) / 128) * 8 }
  static let fourK = DesktopExtent(w: 3840, h: 2160)
  static let fiveK = DesktopExtent(w: 5120, h: 2880)
  private init(w: Int, h: Int) { self.w = w; self.h = h }
  var header: Data {
    Data("SIZE".utf8) + Data([UInt8(w >> 8), UInt8(w & 255), UInt8(h >> 8), UInt8(h & 255)])
  }
  // The Mac tile encoder has a fixed 5K ceiling. Keep the workspace aspect
  // and an integral 16:9 image; only the capture surface changes size.
  static func fittingMacWindow(_ size: CGSize) -> Self? {
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
    let units = Int(max(40, min(320, size.width / 16, size.height / 9)))
    return Self(w: units * 16, h: units * 9)
  }
  // The negotiated stream size can differ from the workspace backing size.
  // Leave upscaling to the viewer instead of sending interpolated pixels.
  func limitedToBacking(_ pixels: Int?) -> Self {
    guard let pixels, pixels >= 640, pixels < w else { return self }
    return Self(w: pixels / 16 * 16, h: pixels / 16 * 9)
  }
  init(macHeader data: Data) throws {
    try self.init(header: data)
    guard (640...5120).contains(w), w * 9 == h * 16 else { throw Fault.invalid }
  }
  init(header: Data) throws {
    guard header.count == 8, header.starts(with: "SIZE".utf8) else { throw Fault.invalid }
    let bytes = [UInt8](header)
    let w = Int(bytes[4]) * 256 + Int(bytes[5])
    let h = Int(bytes[6]) * 256 + Int(bytes[7])
    guard (1...8192).contains(w), (1...8192).contains(h), w * h <= 33_554_432
    else { throw Fault.invalid }
    self.init(w: w, h: h)
  }
}

enum Fault: String, Error, LocalizedError {
  case bridge =
    "Connect the Macs with Thunderbolt and wait for Thunderbolt Bridge to get an IPv4 address."
  case expired =
    "Could not connect. Check Local Network access on both Macs and try again."
  case closed = "The other Mac disconnected or stopped responding."
  case invalid = "The received data failed validation. Start a new session."
  case unavailable = "This Mac couldn’t allocate the display buffers."
  case audioUnavailable = "System audio capture or playback is unavailable."
  case playbackUnavailable = "This Mac couldn’t play sound. Check its sound output. Retrying…"
  case unsupportedAudioRate = "Unsupported sample rate. Choose 44.1, 48, 88.2 or 96 kHz."
  case busy = "Another session is already listening."
  var errorDescription: String? { rawValue }
}

func randomData(_ count: Int) -> Data {
  var data = Data(count: count)
  data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
  return data
}

func bridgeAddress() throws -> String {
  var start: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&start) == 0 else { throw Fault.bridge }
  defer { freeifaddrs(start) }
  var cur = start
  while let p = cur {
    let entry = p.pointee
    cur = entry.ifa_next
    if String(cString: entry.ifa_name) == "bridge0", let a = entry.ifa_addr,
      a.pointee.sa_family == AF_INET
    {
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      if getnameinfo(
        a, socklen_t(a.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0
      {
        return String(cString: buf)
      }
    }
  }
  throw Fault.bridge
}

func address(_ ip: String, _ port: UInt16) throws -> sockaddr_in {
  var a = sockaddr_in()
  a.sin_len = 16
  a.sin_family = UInt8(AF_INET)
  a.sin_port = port.bigEndian
  guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { throw Fault.invalid }
  return a
}

final class Wire {
  let fd: Int32
  init(fd: Int32) { self.fd = fd }
  deinit { close(fd) }
  func stop() { shutdown(fd, SHUT_RDWR) }
  static func connect(_ ip: String, listen: Bool, port: UInt16 = 49379) throws -> Wire {
    let localIP = try bridgeAddress()
    let sock = socket(AF_INET, SOCK_STREAM, 0)
    guard sock >= 0 else { throw Fault.bridge }
    var owns = true
    defer { if owns { close(sock) } }
    var index = if_nametoindex("bridge0")
    var yes: Int32 = 1
    guard index != 0, setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &index, 4) == 0 else {
      throw Fault.bridge
    }
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, 4)
    var local = try address(localIP, listen ? port : 0)
    let b = withUnsafePointer(to: &local) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, 16) }
    }
    guard b == 0 else { throw Fault.busy }
    if listen {
      guard Darwin.listen(sock, 2) == 0, fcntl(sock, F_SETFL, O_NONBLOCK) == 0 else {
        throw Fault.busy
      }
      owns = false
      return Wire(fd: sock)
    }
    var peer = try address(ip, port)
    var seconds: UInt32 = 8
    setsockopt(sock, IPPROTO_TCP, TCP_CONNECTIONTIMEOUT, &seconds, 4)
    let result = withUnsafePointer(to: &peer) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(sock, $0, 16) }
    }
    guard result == 0 else { throw Fault.expired }
    owns = false
    return Wire.configured(sock)
  }
  func incoming() -> (Wire, String)? {
    var a = sockaddr_in()
    var length: socklen_t = 16
    let client = withUnsafeMutablePointer(to: &a) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) }
    }
    guard client >= 0 else { return nil }
    guard fcntl(client, F_SETFL, 0) == 0 else {
      close(client)
      return nil
    }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &a.sin_addr, &buf, socklen_t(buf.count)) != nil else {
      close(client)
      return nil
    }
    return (Wire.configured(client), String(cString: buf))
  }
  static func configured(_ client: Int32) -> Wire {
    var yes: Int32 = 1
    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, 4)
    setsockopt(client, SOL_SOCKET, SO_KEEPALIVE, &yes, 4)
    var idle: Int32 = 5
    setsockopt(client, IPPROTO_TCP, TCP_KEEPALIVE, &idle, 4)
    var interval: Int32 = 2
    var probes: Int32 = 3
    setsockopt(client, IPPROTO_TCP, TCP_KEEPINTVL, &interval, 4)
    setsockopt(client, IPPROTO_TCP, TCP_KEEPCNT, &probes, 4)
    var timeout = timeval(tv_sec: 8, tv_usec: 0)
    setsockopt(
      client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    return Wire(fd: client)
  }
  func readTimeout(milliseconds: Int) throws {
    var t = timeval(tv_sec: milliseconds / 1000, tv_usec: Int32(milliseconds % 1000) * 1000)
    guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout.size(ofValue: t))) == 0
    else { throw Fault.unavailable }
  }
  func writeTimeout(seconds: Int) throws {
    var t = timeval(tv_sec: seconds, tv_usec: 0)
    guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout.size(ofValue: t))) == 0
    else { throw Fault.unavailable }
  }
  func send(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var i = 0
      while i < bytes.count {
        let n = write(fd, bytes.baseAddress! + i, bytes.count - i)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Fault.closed }
        i += n
      }
    }
  }
  func readExactly(_ count: Int, allowIdle: Bool = false) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { bytes in
      var i = 0
      while i < count {
        let n = read(fd, bytes.baseAddress! + i, count - i)
        if n < 0 && errno == EINTR { continue }
        // A quiet desktop can wait indefinitely between records. Once a
        // record starts, every read must make progress within SO_RCVTIMEO.
        if n < 0 && errno == EAGAIN && allowIdle && i == 0 { continue }
        guard n > 0 else { throw Fault.closed }
        i += n
      }
    }
    return data
  }
}

// Optional channels opened beside a display session. The Mac being connected
// to listens on a port only while its option is on.
enum SideChannel: String {
  case system = "DSA1"
  case microphone = "DSI1"
  case clipboard = "DSC1"
  case files = "DSF1"
  var port: UInt16 {
    switch self {
    case .system: return 49381
    case .microphone: return 49382
    case .clipboard: return 49383
    case .files: return 49384
    }
  }
}

// An outgoing connect can finish after the user has stopped sharing.
final class Connection {
  private let lock = NSLock()
  private var wire: Wire?
  private var cancelled = false
  func attach(_ wire: Wire) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !cancelled else { throw Fault.closed }
    self.wire = wire
  }
  func checkActive() throws {
    lock.lock()
    defer { lock.unlock() }
    if cancelled { throw Fault.closed }
  }
  func stop() {
    lock.lock()
    defer { lock.unlock() }
    cancelled = true
    wire?.stop()
  }
}

// One ordered writer and one reader. Separate keys and counters for each direction.
final class Session {
  let wire: Wire
  let tx: SymmetricKey, rx: SymmetricKey
  private let challenges: Data
  private var sent: UInt64 = 0, received: UInt64 = 0
  // A nil rate selects the 0.2 wire format. Only switch after *both* ends
  // authenticate support, even if an outdated discovery packet is received.
  private(set) var tileRate: Int?
  private(set) var virtualExtent = DesktopExtent.fiveK
  private(set) var nativeDisplay = false
  private(set) var liveMac = false
  private(set) var reverseControl: Bool?
  init(
    _ wire: Wire, identity: Curve25519.KeyAgreement.PrivateKey, peer: Data, host: Bool,
    offerRate: Int? = nil, offer4K: Bool = false, offerLiveMac: Bool = false, menu: Bool = false, boundTo video: Session? = nil,
    channel: SideChannel = .system
  ) throws {
    self.wire = wire
    // One relative kernel timeout covers authentication and partial reads,
    // with no extra poll or socket option calls on the packet path.
    try wire.readTimeout(milliseconds: 10_000)
    let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
    let shared = try identity.sharedSecretFromKeyAgreement(with: other)
    let local = identity.publicKey.rawRepresentation
    // Fresh per-connection challenges under the paired key agreement.
    let mine = randomData(32)
    try wire.send(mine)
    let theirs = try wire.readExactly(32)
    challenges = host ? mine + theirs : theirs + mine
    var context = Data((video != nil ? channel.rawValue : menu ? "DSM1" : "DSS4").utf8)
    // Bind this optional channel to the current display connection.
    if let video { context.append(video.challenges) }
    context.append(host ? local + peer : peer + local)
    context.append(challenges)
    func derive(_ role: String) -> SymmetricKey {
      shared.hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: context, sharedInfo: Data(role.utf8), outputByteCount: 32)
    }
    tx = derive(host ? "display" : "input")
    rx = derive(host ? "input" : "display")
    let legacy = Data("ready".utf8)
    // Keep the five-byte hello. Only two matching authenticated offers
    // can change the virtual stream size. Discovery alone never selects it.
    let tiles = Data("TIL1".utf8)
    let uhd = Data("UHD1".utf8)
    // These offers retain the initial 4K/5K choice but also permit SIZE
    // and CURS records between frames. Never infer support from UDP alone.
    let mac = Data("MAC1".utf8), mac4K = Data("MAC4".utf8)
    let magic = offerLiveMac ? (offer4K ? mac4K : mac) : (offer4K ? uhd : tiles)
    let offer = offerRate.map { UInt8(min(120, max(60, $0))) }
    try send(offer.map { magic + Data([$0]) } ?? legacy)
    let answer = try receive(limit: 5, allowIdle: false)
    if menu || video != nil { guard answer == legacy else { throw Fault.invalid } }
    // Extended roles are authenticated, never selected by UDP discovery.
    if host, let offer, answer.count == 5, answer.starts(with: Data("NAT1".utf8)),
      let rate = answer.last, (60...120).contains(rate) {
      tileRate = Int(min(offer, rate))
      nativeDisplay = true
    } else if host, let offer, answer.count == 5, answer.starts(with: Data("REV1".utf8)),
      let control = answer.last, control <= 1 {
      tileRate = Int(offer)
      reverseControl = control == 1
    } else if answer != legacy {
      let supportsLive = answer.starts(with: mac) || answer.starts(with: mac4K)
      let accepts4K = answer.starts(with: uhd) || answer.starts(with: mac4K)
      guard answer.count == 5, supportsLive || accepts4K || answer.starts(with: tiles), let rate = answer.last,
        (60...120).contains(rate)
      else { throw Fault.invalid }
      if let offer {
        tileRate = Int(min(offer, rate))
        liveMac = offerLiveMac && supportsLive
        if offer4K && accepts4K { virtualExtent = .fourK }
      }
    }
  }
  private func counter(_ value: UInt64) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
  }
  func send(_ plain: Data) throws {
    let box = try AES.GCM.seal(plain, using: tx, authenticating: counter(sent))
    guard let data = box.combined else { throw Fault.invalid }
    let header = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
    if data.count <= 2048 {
      try wire.send(header + data)
    } else {
      try wire.send(header)
      try wire.send(data)
    }
    sent += 1
  }
  func receive(limit: Int, allowIdle: Bool = true) throws -> Data {
    let length = try wire.readExactly(4, allowIdle: allowIdle).withUnsafeBytes {
      Int($0.loadUnaligned(as: UInt32.self).bigEndian)
    }
    guard length >= 28, length <= limit + 28 else { throw Fault.invalid }
    let box = try AES.GCM.SealedBox(combined: wire.readExactly(length))
    let data = try AES.GCM.open(box, using: rx, authenticating: counter(received))
    received += 1
    return data
  }

  // Encrypt in bounded records. The viewer can authenticate one piece while
  // the host is still sending the next. A short final record ends the frame.
  static let chunkBytes = 512 * 1024
  static let decoded = Data([0])
  func sendFrame(_ packet: UnsafeRawBufferPointer) throws {
    guard packet.count >= 4, packet.count <= DSSPacketLimit, let base = packet.baseAddress
    else { throw Fault.invalid }
    var offset = 0
    while true {
      let count = min(Self.chunkBytes, packet.count - offset)
      let chunk = Data(
        bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset),
        count: count, deallocator: .none)
      try send(chunk)
      if count < Self.chunkBytes { break }
      offset += count
    }
  }
  func receiveFrame(limit: Int = Int(DSSPacketLimit)) throws -> Data {
    var packet = try receive(limit: min(Self.chunkBytes, limit))
    if packet.count == Self.chunkBytes {
      packet.reserveCapacity(limit)
      while true {
        // A full chunk promises another record, even for an exact multiple.
        let part = try receive(limit: min(Self.chunkBytes, limit - packet.count), allowIdle: false)
        packet.append(part)
        if part.count < Self.chunkBytes { break }
      }
    }
    guard packet.count >= 4 else { throw Fault.invalid }
    return packet
  }
}
