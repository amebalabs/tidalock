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
  static let url = folder.appendingPathComponent("assets/complex_modifications/tidalock-keyboard.json")

  static func installRule() throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let data = Data(rule.utf8)
    if (try? Data(contentsOf: url)) != data {
      try data.write(to: url, options: .withoutOverwriting)
    }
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
      let first = rules.first(where: { $0["enabled"] as? Bool != false })
    else { return false }
    return first["description"] as? String == "Tidalock: keyboard passthrough to Omarchy"
  }

  // Serialize CLI writes across viewer replacements. Completion from an old
  // focus interval must never reactivate the bridge in a new one.
  private static let updates = DispatchQueue(label: "tidalock.karabiner")
  private var generation = 0
  private(set) var active = false

  private var requested = false
  func capture(_ enabled: Bool) {
    generation += 1
    let token = generation
    active = false
    guard Self.available, requested || FileManager.default.fileExists(atPath: Self.url.path) else { return }
    requested = enabled
    Self.updates.async {
      let config = Self.folder.appendingPathComponent("karabiner.json")
      let activate = enabled && (try? Data(contentsOf: config)).map(Self.enabled(in:)) == true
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
