import CoreGraphics
import Foundation
import Utils

/// Recognises the Globe key tap: fn pressed and released with no other key between.
public struct GlobeTapDetector {
    private var isDown = false
    private var interrupted = false

    public init() {}

    /// Feed fn-key `flagsChanged` events. Returns true when a clean tap completes.
    public mutating func fnFlagsChanged(isPressed: Bool) -> Bool {
        if isPressed {
            isDown = true
            interrupted = false
            return false
        }
        defer { isDown = false }
        return isDown && !interrupted
    }

    /// Any key pressed while fn is held turns it into a combination, not a tap.
    public mutating func otherKeyPressed() {
        if isDown { interrupted = true }
    }
}

/// Switches the keyboard layout itself, synchronously, when the user presses
/// Globe or the system's switch shortcut.
///
/// macOS commits that switch lazily (around the first typed key) and sometimes
/// undoes it, so letters come out in the wrong layout. With the system's own
/// handling turned off (see `SystemGlobeAction`), SwitchFix is the only party that
/// changes the layout: it selects the next source on the key press, before the next
/// keystroke exists, and there is nothing left to race with.
public final class LayoutSwitcher {
    struct Shortcut: Equatable {
        let keyCode: UInt16
        let modifiers: UInt64
    }

    private let manager: InputSourceManager
    private var globe = GlobeTapDetector()
    private var shortcuts: [Shortcut] = []
    /// Key codes whose key-down was swallowed, so their key-up is swallowed too.
    private var swallowedKeyCodes: Set<UInt16> = []
    private static let fnKeyCode: UInt16 = 63
    private static let relevantMask: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

    /// True when the event tap can drop events (an active tap, not listen-only).
    public var canSwallow = false
    /// True when the system's own Globe action is off, so SwitchFix must switch.
    public var handlesGlobe = false

    public init(manager: InputSourceManager = .shared) {
        self.manager = manager
        reloadShortcuts()
    }

    /// Re-read the system shortcuts (they can be changed in System Settings).
    public func reloadShortcuts() {
        let hotkeys = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys")
        // 60: previous input source, 61: next source in the input menu.
        var found: [Shortcut] = []
        for (id, fallback) in [("60", Shortcut(keyCode: 49, modifiers: CGEventFlags.maskControl.rawValue)),
                               ("61", nil as Shortcut?)] {
            if let shortcut = Self.parse(hotkeys?[id] as? [String: Any], fallback: fallback) {
                found.append(shortcut)
            }
        }
        shortcuts = found
    }

    static func parse(_ entry: [String: Any]?, fallback: Shortcut?) -> Shortcut? {
        guard let entry else { return fallback }
        if let enabled = entry["enabled"] as? Bool, !enabled { return nil }
        guard let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int],
              parameters.count >= 3, parameters[1] >= 0, parameters[1] < 128 else {
            return fallback
        }
        return Shortcut(keyCode: UInt16(parameters[1]), modifiers: UInt64(parameters[2]))
    }

    /// Returns true when the event must not reach the system or the app.
    public func keyDown(keyCode: UInt16, flags: CGEventFlags, isAutorepeat: Bool) -> Bool {
        globe.otherKeyPressed()
        guard canSwallow, shortcuts.contains(where: { matches($0, keyCode: keyCode, flags: flags) }) else {
            return false
        }
        swallowedKeyCodes.insert(keyCode)
        if !isAutorepeat { switchToNext(via: "shortcut") }
        return true
    }

    public func keyUp(keyCode: UInt16) -> Bool {
        swallowedKeyCodes.remove(keyCode) != nil
    }

    /// Returns true when the event must not reach the system or the app.
    public func flagsChanged(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard keyCode == Self.fnKeyCode else { return false }
        if globe.fnFlagsChanged(isPressed: flags.contains(.maskSecondaryFn)), handlesGlobe {
            switchToNext(via: "globe")
        }
        // The system's own Globe handling (and its popup) must not see the key.
        return handlesGlobe && canSwallow
    }

    private func matches(_ shortcut: Shortcut, keyCode: UInt16, flags: CGEventFlags) -> Bool {
        shortcut.keyCode == keyCode &&
            flags.intersection(Self.relevantMask) == CGEventFlags(rawValue: shortcut.modifiers).intersection(Self.relevantMask)
    }

    private func switchToNext(via origin: String) {
        let cycle = manager.switchCycleSourceIDs()
        manager.refreshCurrentInputSource()
        let current = manager.currentInputSourceID()
        guard cycle.count >= 2, let index = cycle.firstIndex(of: current) else {
            SwitchFixLog.source.notice("switch via \(origin): current \(current) is not in the cycle, ignored")
            return
        }
        let target = cycle[(index + 1) % cycle.count]
        guard let layout = Layout.allCases.first(where: { $0.matches(sourceID: target) }) else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        manager.switchTo(layout)
        let micros = (DispatchTime.now().uptimeNanoseconds &- started) / 1000
        SwitchFixLog.source.notice("switch via \(origin): \(current) -> \(target) in \(micros) us")
    }
}

/// Turns the system's Globe-key action off while SwitchFix switches layouts
/// itself, and puts the user's original choice back afterwards.
public enum SystemGlobeAction {
    private static let domain = "com.apple.HIToolbox"
    private static let key = "AppleFnUsageType"
    private static let backupKey = "SwitchFix_originalFnUsage"
    private static let unset = -1

    /// True when the system would switch layouts on a Globe tap.
    public static func systemSwitchesLayout() -> Bool {
        let value = currentValue()
        return value == nil || value == 1
    }

    /// Returns true when the system Globe action is now off.
    @discardableResult
    public static func disable() -> Bool {
        let backup = UserDefaults.standard
        if backup.object(forKey: backupKey) == nil {
            backup.set(currentValue() ?? unset, forKey: backupKey)
        }
        write(0)
        return currentValue() == 0
    }

    /// Put the original value back (no-op when SwitchFix never changed it).
    public static func restore() {
        let backup = UserDefaults.standard
        guard let original = backup.object(forKey: backupKey) as? Int else { return }
        if original == unset {
            CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        } else {
            write(original)
        }
        backup.removeObject(forKey: backupKey)
    }

    private static func currentValue() -> Int? {
        CFPreferencesAppSynchronize(domain as CFString)
        return CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Int
    }

    private static func write(_ value: Int) {
        CFPreferencesSetValue(key as CFString, value as CFNumber, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
}
