import CryptoKit
import Foundation
import Security

// Only store a computer after an explicit host-side pairing. There is no
// username, network address or display name in the saved record.
struct Pairing: Codable {
  let role: Role
  let privateKey: Data
  let remoteKey: Data
  let control: Bool
  func matches(_ candidate: Data, role local: Role) -> Bool {
    role == local && remoteKey == candidate && remoteKey.count == 32
  }
}

struct PairStore {
  let service: String
  init(service: String = "org.directscreensharing.mac.pair.v1") { self.service = service }
  private var query: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: "Paired Mac", kSecAttrSynchronizable as String: false,
    ]
  }
  enum Failure: Error {
    case inaccessible(OSStatus)
    case invalid
  }
  func load() throws -> Pairing? {
    var q = query
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    q[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let bytes = item as? Data else {
      throw Failure.inaccessible(status)
    }
    let value = try JSONDecoder().decode(Pairing.self, from: bytes)
    guard value.remoteKey.count == 32, value.privateKey.count == 32 else { throw Failure.invalid }
    return value
  }
  func save(_ pairing: Pairing) throws {
    var add = query
    add[kSecValueData as String] = try JSONEncoder().encode(pairing)
    add[kSecAttrLabel as String] = "Tidalock pairing"
    add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(add as CFDictionary, nil)
    guard status == errSecSuccess else { throw Failure.inaccessible(status) }
  }
  func remove() throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure.inaccessible(status)
    }
  }
}

struct Recovery {
  var paused = false
  var failures = 0
  var next = Date.distantPast
  mutating func connected() {
    failures = 0
    next = .distantPast
  }
  mutating func retry(after now: Date) {
    failures = min(5, failures + 1)
    next = now.addingTimeInterval(Double(1 << (failures - 1)))
  }
  func shouldResume(pair: Pairing?, peer: Peer?, at now: Date) -> Bool {
    guard !paused, now >= next, let peer, peer.info.ready, peer.info.role == .secondary else {
      return false
    }
    return pair?.matches(peer.info.key, role: .main) == true
  }
}
