import Foundation

/// The keyboard shortcut that opens Spotlight, read from the system's
/// symbolic hotkeys (ID 64). Absent from the plist means the default Cmd+Space.
public struct SpotlightShortcut: Equatable {
    public let keyCode: UInt16
    /// CGEventFlags-compatible modifier mask (Cocoa and CG share these bits).
    public let modifiers: UInt64

    public static let defaultShortcut = SpotlightShortcut(keyCode: 49, modifiers: 0x100000)

    public init(keyCode: UInt16, modifiers: UInt64) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// Returns nil when the user disabled the Spotlight shortcut.
    public static func current() -> SpotlightShortcut? {
        let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys")
        return parse(hotkeys?["64"] as? [String: Any])
    }

    public static func parse(_ entry: [String: Any]?) -> SpotlightShortcut? {
        guard let entry else { return defaultShortcut }
        if let enabled = entry["enabled"] as? Bool, !enabled { return nil }
        guard let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int],
              parameters.count >= 3,
              parameters[1] >= 0, parameters[1] < 128 else {
            return defaultShortcut
        }
        return SpotlightShortcut(keyCode: UInt16(parameters[1]), modifiers: UInt64(parameters[2]))
    }
}
