import AppKit
import ApplicationServices

/// Only simulator IDs from the current test may be presented. Device Hub exposes
/// window titles to Accessibility, so require a unique matching name on both sides.
@MainActor
enum DeviceHub {
  static let identifier = "com.apple.dt.Devices"
  static var permitted: Bool { AXIsProcessTrusted() }

  static func requestAccess() {
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
  }

  static func names(for ids: [String], in devices: [Device]) -> [String]? {
    guard !ids.isEmpty, ids.count <= 2, Set(ids).count == ids.count else { return nil }
    var names = [String]()
    for id in ids {
      guard UUID(uuidString: id) != nil,
        let device = devices.first(where: { $0.id == id }), device.status == "Booted",
        device.os != nil, !device.name.isEmpty,
        devices.filter({ $0.name == device.name }).count == 1
      else { return nil }
      names.append(device.name)
    }
    return names
  }

  private static func attribute(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success else { return nil }
    return result
  }

  private static func windows() -> [AXUIElement]? {
    let hubs = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
    guard hubs.count == 1, let hub = hubs.first else { return nil }
    let app = AXUIElementCreateApplication(hub.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 0.5)
    return attribute(app, kAXWindowsAttribute) as? [AXUIElement]
  }

  // Device Hub 27.3 exposes the bare name in the window list and may append
  // the runtime in Accessibility. Never use prefix matching (Pro vs Pro Max).
  static func windowTitles(for ids: [String], in devices: [Device]) -> [Set<String>]? {
    guard let names = names(for: ids, in: devices) else { return nil }
    let titles: [Set<String>] = names.map { name in
      guard let os = devices.first(where: { $0.name == name })?.os else { return [] }
      return [name, name + " – iOS " + os]
    }
    guard titles.allSatisfy({ !$0.isEmpty }),
      titles.count == 1 || titles[0].isDisjoint(with: titles[1]) else { return nil }
    return titles
  }

  private static func matches(_ titles: Set<String>, in list: [AXUIElement]) -> [AXUIElement] {
    list.filter { window in
      guard let title = attribute(window, kAXTitleAttribute) as? String,
        let id = attribute(window, kAXIdentifierAttribute) as? String,
        id.hasPrefix("deviceWindow-") else { return false }
      return titles.contains(title)
    }
  }

  static func show(_ ids: [String], devices: [Device]) async -> String? {
    guard !ids.isEmpty else { return nil }
    guard let hub = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
      return "Device Hub is unavailable. Check the selected Xcode installation."
    }
    for id in ids {
      guard UUID(uuidString: id) != nil,
        devices.contains(where: { $0.id == id && $0.os != nil && $0.status == "Booted" }),
        let url = URL(string: "devices://device/open?id=" + id)
      else { return "Check the selected simulator in Device Hub." }
      do {
        _ = try await NSWorkspace.shared.open(
          [url], withApplicationAt: hub, configuration: NSWorkspace.OpenConfiguration())
        try await Task.sleep(for: .milliseconds(220))
      } catch { return "Device Hub could not open the simulator window." }
    }
    guard ids.count == 2, permitted else { return nil }
    guard let titles = windowTitles(for: ids, in: devices) else { return ambiguous }
    for _ in 0..<20 {
      if let list = windows() {
        let pair = titles.map { matches($0, in: list) }
        if pair.allSatisfy({ $0.count == 1 }) {
          return arrange(pair.map { $0[0] }) ? nil : "Drag the Device Hub windows side by side."
        }
      }
      try? await Task.sleep(for: .milliseconds(150))
    }
    return ambiguous
  }

  private static func arrange(_ pair: [AXUIElement]) -> Bool {
    guard let screen = NSScreen.main, let primary = NSScreen.screens.first else { return false }
    let frame = screen.visibleFrame
    let gap: CGFloat = 12
    let width = (frame.width - gap * 3) / 2
    for (index, window) in pair.enumerated() {
      _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
      guard let value = attribute(window, kAXSizeAttribute),
        CFGetTypeID(value) == AXValueGetTypeID() else { return false }
      var size = CGSize.zero
      guard AXValueGetValue(value as! AXValue, .cgSize, &size), size.width > 0, size.height > 0
      else { return false }
      let scale = min(1, width / size.width, (frame.height - 2 * gap) / size.height)
      if scale < 1 {
        size = CGSize(width: size.width * scale, height: size.height * scale)
        guard let newSize = AXValueCreate(.cgSize, &size),
          AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, newSize) == .success
        else { return false }
      }
      var origin = CGPoint(
        x: index == 0 ? frame.midX - gap / 2 - size.width : frame.midX + gap / 2,
        y: primary.frame.maxY - frame.midY - size.height / 2)
      guard let point = AXValueCreate(.cgPoint, &origin),
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, point) == .success
      else { return false }
      _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }
    return true
  }

  static let ambiguous = "Could not uniquely identify both Device Hub windows. Check simulator names."
  static func close(_ ids: [String], devices: [Device]) async -> String? {
    guard permitted else {
      return "Test stopped. Allow Diagnostics in macOS Accessibility to close Device Hub windows."
    }
    guard ids.count == 2, let titles = windowTitles(for: ids, in: devices), let list = windows() else {
      return ambiguous
    }
    var targets = [(Set<String>, AXUIElement, AXUIElement)]()
    for title in titles {
      let found = matches(title, in: list)
      guard found.count == 1, let window = found.first,
        let button = attribute(window, kAXCloseButtonAttribute),
        CFGetTypeID(button) == AXUIElementGetTypeID() else { return ambiguous }
      targets.append((title, window, button as! AXUIElement))
    }
    for (title, window, button) in targets {
      guard let current = attribute(window, kAXTitleAttribute) as? String, title.contains(current),
        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
        return "Test stopped. Please close the remaining Device Hub windows manually."
      }
    }
    for _ in 0..<12 {
      try? await Task.sleep(for: .milliseconds(150))
      if let current = windows(), titles.allSatisfy({ matches($0, in: current).isEmpty }) { return nil }
    }
    return "Test stopped. Check whether Device Hub closed both windows."
  }
}
