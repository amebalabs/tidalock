import Foundation
import OSLog

// Karabiner already owns the keyboard. Its first matching complex modification
// wins, so a scoped identity rule bypasses later mappings without changing profiles.
final class Karabiner {
  static let cli: String = {
    let bundled = "/Applications/Karabiner-Elements.app/Contents/Helpers/karabiner_cli"
    if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
    return "/Library/Application Support/org.pqrs/Karabiner-Elements/bin/karabiner_cli"
  }()
  static var available: Bool { FileManager.default.isExecutableFile(atPath: cli) }
  static let rule = #"""
    {
      "title": "Tidalock",
      "rules": [{
        "description": "Tidalock: keyboard passthrough to Omarchy",
        "manipulators": [{
          "type": "basic",
          "from": { "key_code": "caps_lock", "modifiers": { "optional": ["any"] } },
          "to": [{ "key_code": "f20" }],
          "conditions": [
            { "type": "frontmost_application_if", "bundle_identifiers": ["^com\\.melonamin\\.tidalock$"] },
            { "type": "variable_if", "name": "tidalock_omarchy", "value": 1 }
          ]
        }, {
          "type": "basic",
          "from": { "any": "key_code", "modifiers": { "optional": ["any"] } },
          "to": [{ "from_event": true }],
          "conditions": [
            { "type": "frontmost_application_if", "bundle_identifiers": ["^com\\.melonamin\\.tidalock$"] },
            { "type": "variable_if", "name": "tidalock_omarchy", "value": 1 }
          ]
        }]
      }]
    }
    """#

  static let folder = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/karabiner")
  static let url = folder.appendingPathComponent("assets/complex_modifications/tidalock-keyboard-v1.json")

  static func installRule() throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = Data(rule.utf8)
    if (try? Data(contentsOf: url)) != data {
      try data.write(to: url, options: .withoutOverwriting)
    }
  }

  static var configured: Bool {
    let config = folder.appendingPathComponent("karabiner.json")
    guard let data = try? Data(contentsOf: config) else { return false }
    return enabled(in: data)
  }

  // An imported asset alone doesn't mean the rule is active. Don't consume a
  // real F20 when the selected profile has no bridge or it has been disabled.
  static func enabled(in data: Data) -> Bool {
    typealias Object = [String: Any]
    guard let config = try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? Object,
      let profiles = config["profiles"] as? [Object],
      let profile = profiles.first(where: { $0["selected"] as? Bool == true }),
      let complex = profile["complex_modifications"] as? Object,
      let rules = complex["rules"] as? [Object],
      let first = rules.first(where: { $0["enabled"] as? Bool != false }),
      let bindings = first["manipulators"] as? [Object], bindings.count == 2,
      let caps = bindings[0]["from"] as? Object, caps["key_code"] as? String == "caps_lock",
      let carrier = bindings[0]["to"] as? [Object], carrier.count == 1,
      carrier[0]["key_code"] as? String == "f20",
      let any = bindings[1]["from"] as? Object, any["any"] as? String == "key_code",
      let pass = bindings[1]["to"] as? [Object], pass.count == 1,
      pass[0]["from_event"] as? Bool == true
    else { return false }
    return first["description"] as? String == "Tidalock: keyboard passthrough to Omarchy"
  }

  // Serialize CLI writes across viewer replacements. Completion from an old
  // focus interval must never reactivate the bridge in a new one.
  private static let updates = DispatchQueue(label: "tidalock.karabiner")
  private static let pending = DispatchGroup()

  // A closing viewer may already have queued its reset. Drain the same
  // serial queue on quit, with a bound in case the external helper stalls.
  static func finishUpdates() {
    if pending.wait(timeout: .now() + 1) == .timedOut {
      Logger().error("Timed out resetting Karabiner passthrough")
    }
  }

  private var generation = 0
  private(set) var active = false

  func capture(_ enabled: Bool) {
    generation += 1
    let token = generation
    active = false
    // Karabiner copies rules into its profile. Removing the import file
    // does not remove an enabled rule or clear the last variable value.
    guard Self.available else { return }
    Self.updates.async(group: Self.pending) {
      let activate = enabled && Self.configured
      let process = Process()
      process.executableURL = URL(fileURLWithPath: Self.cli)
      process.arguments = ["--set-variables", "{\"tidalock_omarchy\":\(activate ? 1 : 0)}"]
      do {
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
          Logger().error("Karabiner rejected the passthrough variable")
          return
        }
        DispatchQueue.main.async {
          if self.generation == token { self.active = activate }
        }
      } catch { Logger().error("Could not update Karabiner passthrough") }
    }
  }
}
