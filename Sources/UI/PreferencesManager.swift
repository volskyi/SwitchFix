import Foundation
import CoreGraphics
import ServiceManagement
import Utils

public enum CorrectionMode: String {
    case automatic
    case hotkey
    case layoutSwitch
}

public class PreferencesManager {
    public static let shared = PreferencesManager()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let isEnabled = "SwitchFix_isEnabled"
        static let launchAtLogin = "SwitchFix_launchAtLogin"
        static let correctionMode = "SwitchFix_correctionMode"
        static let hotkeyKeyCode = "SwitchFix_hotkeyKeyCode"
        static let hotkeyModifiers = "SwitchFix_hotkeyModifiers"
        static let revertHotkeyKeyCode = "SwitchFix_revertHotkeyKeyCode"
        static let revertHotkeyModifiers = "SwitchFix_revertHotkeyModifiers"
        static let rememberLayoutPerApp = "SwitchFix_rememberLayoutPerApp"
        static let englishInSpotlight = "SwitchFix_englishInSpotlight"
    }

    public var isEnabled: Bool {
        get { defaults.object(forKey: Keys.isEnabled) as? Bool ?? true }
        set {
            guard newValue != isEnabled else { return }
            defaults.set(newValue, forKey: Keys.isEnabled)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Restore each app's last-used layout when it becomes active. Replaces
    /// macOS's "Automatically switch to a document's input source", which
    /// intermittently reverts a manual layout switch a few milliseconds later.
    public var rememberLayoutPerApp: Bool {
        get { defaults.object(forKey: Keys.rememberLayoutPerApp) as? Bool ?? true }
        set {
            guard newValue != rememberLayoutPerApp else { return }
            defaults.set(newValue, forKey: Keys.rememberLayoutPerApp)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Switch to English when the Spotlight shortcut is pressed, and put the
    /// previous layout back when Spotlight is dismissed with Esc or Return.
    public var englishInSpotlight: Bool {
        get { defaults.object(forKey: Keys.englishInSpotlight) as? Bool ?? true }
        set {
            guard newValue != englishInSpotlight else { return }
            defaults.set(newValue, forKey: Keys.englishInSpotlight)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    public var launchAtLogin: Bool {
        get { defaults.bool(forKey: Keys.launchAtLogin) }
        set {
            defaults.set(newValue, forKey: Keys.launchAtLogin)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
            
            if #available(macOS 13.0, *) {
                do {
                    if newValue {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                } catch {
                    SwitchFixLog.preferences.error("Failed to toggle launch at login: \(error)")
                }
            }
        }
    }

    public var correctionMode: CorrectionMode {
        get {
            guard let raw = defaults.string(forKey: Keys.correctionMode),
                  let mode = CorrectionMode(rawValue: raw) else {
                return .automatic
            }
            return mode
        }
        set {
            guard newValue != self.correctionMode else { return }
            defaults.set(newValue.rawValue, forKey: Keys.correctionMode)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Hotkey virtual key code (default: Space = 49)
    public var hotkeyKeyCode: UInt16 {
        get {
            // Key code 0 is the letter "A"; only fall back when the key is truly unset.
            guard let val = defaults.object(forKey: Keys.hotkeyKeyCode) as? Int else { return 49 }
            return UInt16(truncatingIfNeeded: val)
        }
        set {
            guard newValue != self.hotkeyKeyCode else { return }
            defaults.set(Int(newValue), forKey: Keys.hotkeyKeyCode)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Hotkey modifier flags as raw UInt64 (default: Ctrl+Shift)
    public var hotkeyModifiers: UInt64 {
        get {
            let val = defaults.object(forKey: Keys.hotkeyModifiers) as? UInt64
            // Default: Control + Shift
            return val ?? (CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue)
        }
        set {
            guard newValue != self.hotkeyModifiers else { return }
            defaults.set(newValue, forKey: Keys.hotkeyModifiers)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Revert-hotkey virtual key code (default: Z = 6, i.e. Ctrl+Shift+Z).
    ///
    /// CapsLock used to be the default, but on a Mac with a Cyrillic input source
    /// macOS itself binds CapsLock to input-source switching, and it toggles caps
    /// either way — so pressing it switched the layout instead of reverting.
    public var revertHotkeyKeyCode: UInt16 {
        get {
            // Key code 0 is the letter "A"; only fall back when the key is truly unset.
            guard let val = defaults.object(forKey: Keys.revertHotkeyKeyCode) as? Int else { return 6 }
            return UInt16(truncatingIfNeeded: val)
        }
        set {
            guard newValue != self.revertHotkeyKeyCode else { return }
            defaults.set(Int(newValue), forKey: Keys.revertHotkeyKeyCode)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    /// Revert-hotkey modifier flags as raw UInt64 (default: Ctrl+Shift)
    public var revertHotkeyModifiers: UInt64 {
        get {
            guard let val = defaults.object(forKey: Keys.revertHotkeyModifiers) as? UInt64 else {
                return CGEventFlags.maskControl.rawValue | CGEventFlags.maskShift.rawValue
            }
            return val
        }
        set {
            guard newValue != self.revertHotkeyModifiers else { return }
            defaults.set(newValue, forKey: Keys.revertHotkeyModifiers)
            NotificationCenter.default.post(name: .preferencesDidChange, object: nil)
        }
    }

    private init() {}
}

public extension Notification.Name {
    static let preferencesDidChange = Notification.Name("SwitchFix_PreferencesDidChange")
}
