import AppKit
import ApplicationServices
import Darwin

// Called on the file reader, never on the UI thread. AX uses the same
// top-left global coordinates as CGDisplayBounds, including negative origins.
enum FinderDrop {
  static func folder(at point: CGPoint, on display: CGDirectDisplayID) -> URL? {
    let bounds = CGDisplayBounds(display)
    guard AXIsProcessTrusted(), TransferRecord.normalized(point), !bounds.isEmpty else { return nil }
    let x = bounds.minX + min(point.x * bounds.width, bounds.width - 0.01)
    let y = bounds.minY + min(point.y * bounds.height, bounds.height - 0.01)
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &hit) == .success,
      var element = hit else { return nil }
    var finder: pid_t = 0
    guard AXUIElementGetPid(element, &finder) == .success,
      let app = NSRunningApplication(processIdentifier: finder), app.bundleIdentifier == "com.apple.finder",
      app.bundleURL?.path == "/System/Library/CoreServices/Finder.app" else { return nil }

    // Never look through another app to a Finder window underneath. A URL
    // on the hit or an ancestor wins over the enclosing window's document.
    for _ in 0..<24 {
      var owner: pid_t = 0
      guard AXUIElementGetPid(element, &owner) == .success, owner == finder else { return nil }
      func attribute(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
      }
      guard let role = attribute(kAXRoleAttribute) as? String else { return nil }
      if role == kAXWindowRole {
        guard attribute(kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
          let document = attribute(kAXDocumentAttribute) else { return nil }
        return directory(document)
      }
      if let item = attribute(kAXURLAttribute) { return directory(item) }
      guard let parent = attribute(kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
      element = parent as! AXUIElement
    }
    return nil
  }

  private static func directory(_ value: CFTypeRef) -> URL? {
    guard let url = (value as? URL) ?? (value as? String).flatMap({ URL(string: $0) }),
      url.isFileURL, url.baseURL == nil, url.host == nil || url.host == "" || url.host == "localhost",
      url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
      url.path.hasPrefix("/"), url.path != "/", !url.path.utf8.contains(0) else { return nil }
    // Don't follow aliases or symlinks, enter packages or hidden folders,
    // or stage on network volumes. Never create a missing destination.
    var folder = URL(fileURLWithPath: "/", isDirectory: true)
    for part in url.path.split(separator: "/") {
      guard !part.hasPrefix(".") else { return nil }
      folder.appendPathComponent(String(part), isDirectory: true)
      var info = stat()
      guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
        let values = try? folder.resourceValues(forKeys: [.volumeIsLocalKey, .isPackageKey, .isAliasFileKey]),
        values.volumeIsLocal == true, values.isPackage == false, values.isAliasFile == false else { return nil }
    }
    guard folder.path != "/", access(folder.path, W_OK | X_OK) == 0 else { return nil }
    return folder
  }
}
