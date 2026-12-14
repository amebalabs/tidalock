import CryptoKit
import Foundation

// Verify the feed *before* parsing XML or extracting the app. The public
// key and the intended version come from the reviewed source checkout.
func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("Rejected release. \(message)\n".utf8))
  exit(1)
}
func decode(_ value: String) -> Data {
  guard let bytes = Data(base64Encoded: value) else { fail("Invalid base64.") }
  return bytes
}
func verify() throws {
  let args = CommandLine.arguments
  guard args.count == 5 else {
    fail("Expected the asset directory, archive URL, source Info.plist and public key file.")
  }
  let directory = URL(fileURLWithPath: args[1])
  let plist = try Data(contentsOf: URL(fileURLWithPath: args[3]))
  guard
    let info = try PropertyListSerialization.propertyList(from: plist, format: nil)
      as? [String: Any]
  else { fail("Missing source metadata.") }
  let key = try Curve25519.Signing.PublicKey(
    rawRepresentation: decode(
      try String(contentsOfFile: args[4], encoding: .utf8).trimmingCharacters(
        in: .whitespacesAndNewlines)))
  let data = try Data(
    contentsOf: directory.appendingPathComponent("appcast.xml"), options: .mappedIfSafe)
  guard data.count <= 64 * 1024, let feed = String(data: data, encoding: .utf8) else {
    fail("Invalid feed size or encoding.")
  }
  let parts = feed.components(separatedBy: "<!-- sparkle-signatures:\nedSignature: ")
  guard parts.count == 2, let sig = parts[1].components(separatedBy: "\n").first else {
    fail("Missing feed signature.")
  }
  let body = Data(parts[0].utf8)
  guard parts[1] == "\(sig)\nlength: \(body.count)\n-->\n",
    key.isValidSignature(decode(sig), for: body)
  else { fail("Feed signature mismatch.") }
  let xml = try XMLDocument(data: body, options: .nodeLoadExternalEntitiesNever)
  func field(_ path: String) throws -> String {
    let nodes = try xml.nodes(forXPath: "/rss/channel/" + path)
    guard nodes.count == 1, let s = nodes[0].stringValue else {
      fail("Missing or ambiguous feed field.")
    }
    return s
  }
  let archive = try Data(
    contentsOf: directory.appendingPathComponent("Tidalock.zip"),
    options: .mappedIfSafe)
  guard try field("sparkle:bundleIdentifier") == info["CFBundleIdentifier"] as? String,
    try field("item/sparkle:version") == info["CFBundleVersion"] as? String,
    try field("item/sparkle:shortVersionString") == info["CFBundleShortVersionString"] as? String,
    try field("item/sparkle:minimumSystemVersion") == info["LSMinimumSystemVersion"] as? String,
    try field("item/enclosure/@url") == args[2],
    try field("item/enclosure/@length") == String(archive.count),
    key.isValidSignature(decode(try field("item/enclosure/@sparkle:edSignature")), for: archive)
  else { fail("Version, URL, archive size or signature mismatch.") }
  print("Verified signed feed, version, destination and archive.")
}
do { try verify() } catch { fail("Could not read or validate release artifacts.") }
