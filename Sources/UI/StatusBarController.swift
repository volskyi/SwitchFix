import AppKit
import Carbon
import ServiceManagement
import Core
import Utils

public class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem
    private let menu: NSMenu
    private var enableMenuItem: NSMenuItem!
    private var appFilterMenuItem: NSMenuItem!
    private var installedLayoutsMenuItem: NSMenuItem!
    private var conflictMenuItem: NSMenuItem?
    private var conflictSeparatorItem: NSMenuItem?
    private var permissionMenuItems: [NSMenuItem] = []
    private var permissionSeparatorItem: NSMenuItem?

    /// Input source ID the menu bar flag was last drawn for.
    private var renderedSourceID: String?
    private var layoutPollTimer: Timer?

    public override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        // Explicit isEnabled writes (e.g. "App Filtering Unavailable") only take
        // effect when AppKit's auto-enablement is off.
        menu.autoenablesItems = false

        super.init()

        setupIcon()
        setupMenu()

        statusItem.menu = menu
        statusItem.isVisible = true

        startTrackingInputSource()
        schedulePlacementCheck(attempt: 1)
    }

    /// Verify the item actually got a slot in the menu bar, and retry if not.
    ///
    /// On macOS 26 the menu bar is hosted out-of-process by Control Center, and
    /// an item can come back with its window parked off-screen at y = -22 — it
    /// exists, it is "visible", and nothing is drawn. Recreating the item asks
    /// for a slot again, which usually succeeds on a later attempt.
    private func schedulePlacementCheck(attempt: Int) {
        let maxAttempts = 5
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.logStatusItemDiagnostics()

            guard !self.isStatusItemPlaced() else {
                SwitchFixLog.app.notice("status item: placed in the menu bar (attempt \(attempt))")
                return
            }
            guard attempt < maxAttempts else {
                SwitchFixLog.app.error("status item: no menu bar slot after \(maxAttempts) attempts")
                return
            }

            SwitchFixLog.app.notice("status item: no slot yet, recreating (attempt \(attempt + 1))")
            self.recreateStatusItem()
            self.schedulePlacementCheck(attempt: attempt + 1)
        }
    }

    /// A placed item has a backing window inside the screen; a parked one sits at y < 0.
    private func isStatusItemPlaced() -> Bool {
        guard let window = statusItem.button?.window else { return false }
        return window.frame.origin.y >= 0 && window.frame.width > 0
    }

    private func recreateStatusItem() {
        NSStatusBar.system.removeStatusItem(statusItem)
        renderedSourceID = nil
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setupIcon()
        statusItem.menu = menu
        statusItem.isVisible = true
    }

    private func logStatusItemDiagnostics() {
        let log = SwitchFixLog.app
        log.notice("status item: visible=\(statusItem.isVisible) length=\(statusItem.length)")
        if let button = statusItem.button {
            log.notice("status item: button frame=\(NSStringFromRect(button.frame)) image=\(button.image?.size ?? .zero) title='\(button.title)'")
            if let window = button.window {
                log.notice("status item: window number=\(window.windowNumber) frame=\(NSStringFromRect(window.frame)) visible=\(window.isVisible)")
            } else {
                log.notice("status item: button has no window")
            }
        } else {
            log.notice("status item: button is nil")
        }
        let resource = currentFlagDescriptor().resource
        let mainURL = Bundle.main.url(forResource: resource, withExtension: "png")
        let moduleURL = Bundle.module.url(forResource: resource, withExtension: "png")
        log.notice("status item: flag '\(resource)' main=\(mainURL != nil) module=\(moduleURL != nil)")
    }

    private func setupIcon() {
        guard let button = statusItem.button else { return }
        button.toolTip = "SwitchFix"
        refreshFlagIcon(force: true)
    }

    /// Flag resource name and short fallback title for the active input source.
    /// Spanish is not a correction layout, but the flag should still reflect it.
    private func currentFlagDescriptor() -> (resource: String, fallbackTitle: String) {
        let sourceID = InputSourceManager.shared.currentInputSourceID().lowercased()
        if sourceID.contains("spanish") {
            return ("spain-country-flag-icon", "ES")
        }
        switch InputSourceManager.shared.currentLayout() {
        case .english:   return ("united-states-flag-icon", "EN")
        case .ukrainian: return ("ukraine-flag-icon", "UK")
        case .russian:   return ("russia-flag-icon", "RU")
        }
    }

    private func flagImage(named name: String) -> NSImage? {
        // Packaged app: Contents/Resources/<name>.png (Bundle.main)
        // Development build: SPM resource bundle (Bundle.module)
        let url = Bundle.main.url(forResource: name, withExtension: "png")
               ?? Bundle.module.url(forResource: name, withExtension: "png")
        guard let url, let source = NSImage(contentsOf: url) else { return nil }

        // Draw into a new image at menu-bar size, preserving aspect ratio.
        let barHeight = NSStatusBar.system.thickness
        let iconH = barHeight * 0.7
        let iconW = iconH * source.size.width / max(source.size.height, 1)
        return NSImage(size: NSSize(width: iconW, height: iconH), flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            return true
        }
    }

    /// Keep the menu bar flag in step with the real input source.
    ///
    /// The `kTISNotifySelectedKeyboardInputSourceChanged` notification alone is not
    /// enough: it can arrive before `TISCopyCurrentKeyboardInputSource()` reports the
    /// new source, which leaves the flag one layout behind — the menu bar showing EN
    /// while macOS's own indicator near the cursor shows UK. Re-read after the
    /// notification with short delays, and poll as a backstop for missed ones.
    private func startTrackingInputSource() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(inputSourceChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil
        )

        let timer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refreshFlagIcon(force: false)
        }
        // .common so it keeps firing while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        layoutPollTimer = timer
    }

    @objc private func inputSourceChanged() {
        for delay in [0.0, 0.05, 0.15, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshFlagIcon(force: false)
            }
        }
    }

    private func refreshFlagIcon(force: Bool) {
        guard let button = statusItem.button else { return }
        let sourceID = InputSourceManager.shared.currentInputSourceID()
        let isEnabled = PreferencesManager.shared.isEnabled

        guard force || sourceID != renderedSourceID || button.appearsDisabled == isEnabled else { return }
        renderedSourceID = sourceID

        let (resource, fallbackTitle) = currentFlagDescriptor()
        if let flag = flagImage(named: resource) {
            button.image = flag
            button.title = ""
        } else {
            button.image = nil
            button.title = fallbackTitle
        }
        button.appearsDisabled = !isEnabled
    }

    deinit {
        layoutPollTimer?.invalidate()
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func setupMenu() {
        let prefs = PreferencesManager.shared

        menu.delegate = self

        // Enable/Disable toggle
        enableMenuItem = NSMenuItem(
            title: prefs.isEnabled ? "Disable" : "Enable",
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        enableMenuItem.target = self
        menu.addItem(enableMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Correction mode submenu
        let modeMenu = NSMenu()
        let autoItem = NSMenuItem(title: "Automatic", action: #selector(setAutomaticMode), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = prefs.correctionMode == .automatic ? .on : .off
        modeMenu.addItem(autoItem)

        let hotkeyItem = NSMenuItem(title: "Hotkey Only", action: #selector(setHotkeyMode), keyEquivalent: "")
        hotkeyItem.target = self
        hotkeyItem.state = prefs.correctionMode == .hotkey ? .on : .off
        modeMenu.addItem(hotkeyItem)

        let layoutSwitchItem = NSMenuItem(title: "On Layout Switch", action: #selector(setLayoutSwitchMode), keyEquivalent: "")
        layoutSwitchItem.target = self
        layoutSwitchItem.state = prefs.correctionMode == .layoutSwitch ? .on : .off
        modeMenu.addItem(layoutSwitchItem)

        let modeMenuItem = NSMenuItem(title: "Correction Mode", action: nil, keyEquivalent: "")
        modeMenuItem.submenu = modeMenu
        menu.addItem(modeMenuItem)

        menu.addItem(NSMenuItem.separator())

        // App filter toggle for current app
        appFilterMenuItem = NSMenuItem(title: "Enable in Current App", action: #selector(toggleCurrentAppFilter), keyEquivalent: "")
        appFilterMenuItem.target = self
        menu.addItem(appFilterMenuItem)

        let rememberLayoutItem = NSMenuItem(
            title: "Remember Layout per App",
            action: #selector(toggleRememberLayoutPerApp(_:)),
            keyEquivalent: ""
        )
        rememberLayoutItem.target = self
        rememberLayoutItem.state = prefs.rememberLayoutPerApp ? .on : .off
        menu.addItem(rememberLayoutItem)

        let englishInSpotlightItem = NSMenuItem(
            title: "English in Spotlight",
            action: #selector(toggleEnglishInSpotlight(_:)),
            keyEquivalent: ""
        )
        englishInSpotlightItem.target = self
        englishInSpotlightItem.state = prefs.englishInSpotlight ? .on : .off
        menu.addItem(englishInSpotlightItem)

        menu.addItem(NSMenuItem.separator())

        // Installed layouts submenu
        installedLayoutsMenuItem = NSMenuItem(title: "Installed Layouts", action: nil, keyEquivalent: "")
        installedLayoutsMenuItem.submenu = buildInstalledLayoutsMenu()
        menu.addItem(installedLayoutsMenuItem)

        menu.addItem(NSMenuItem.separator())

        // Settings
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())
        
        // Launch at Login
        let loginItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin(_:)),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = prefs.launchAtLogin ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit SwitchFix", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        refreshSystemHotkeyConflictIndicator()
        refreshPermissionIndicators()
    }

    @objc private func openSettings() {
        SettingsWindowController.shared.showSettings()
    }
    
    @objc private func toggleEnabled() {
        let prefs = PreferencesManager.shared
        prefs.isEnabled = !prefs.isEnabled
        enableMenuItem.title = prefs.isEnabled ? "Disable" : "Enable"
        updateIcon()
    }

    @objc private func setAutomaticMode() {
        PreferencesManager.shared.correctionMode = .automatic
        refreshModeMenu()
    }

    @objc private func setHotkeyMode() {
        PreferencesManager.shared.correctionMode = .hotkey
        refreshModeMenu()
    }

    @objc private func setLayoutSwitchMode() {
        PreferencesManager.shared.correctionMode = .layoutSwitch
        refreshModeMenu()
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let prefs = PreferencesManager.shared
        prefs.launchAtLogin = !prefs.launchAtLogin
        // The sender state will update in menuWillOpen, but we can update it immediately too for feedback
        sender.state = prefs.launchAtLogin ? .on : .off
    }

    @objc private func toggleRememberLayoutPerApp(_ sender: NSMenuItem) {
        let prefs = PreferencesManager.shared
        prefs.rememberLayoutPerApp = !prefs.rememberLayoutPerApp
        sender.state = prefs.rememberLayoutPerApp ? .on : .off
    }

    @objc private func toggleEnglishInSpotlight(_ sender: NSMenuItem) {
        let prefs = PreferencesManager.shared
        prefs.englishInSpotlight = !prefs.englishInSpotlight
        sender.state = prefs.englishInSpotlight ? .on : .off
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func refreshModeMenu() {
        let mode = PreferencesManager.shared.correctionMode
        guard let modeMenuItem = menu.items.first(where: { $0.title == "Correction Mode" }),
              let submenu = modeMenuItem.submenu else { return }
        for item in submenu.items {
            if item.title == "Automatic" {
                item.state = mode == .automatic ? .on : .off
            } else if item.title == "Hotkey Only" {
                item.state = mode == .hotkey ? .on : .off
            } else if item.title == "On Layout Switch" {
                item.state = mode == .layoutSwitch ? .on : .off
            }
        }
    }

    private func updateIcon() {
        refreshFlagIcon(force: true)
    }

    /// Redraw the flag from outside (e.g. after a programmatic layout switch).
    public func updateFlagIcon() {
        refreshFlagIcon(force: true)
    }

    @objc private func toggleCurrentAppFilter(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        if AppFilter.shared.isBlacklisted(bundleID) {
            AppFilter.shared.removeFromBlacklist(bundleID)
        } else {
            AppFilter.shared.addToBlacklist(bundleID)
        }
        refreshAppFilterMenuItem()
    }

    private func refreshAppFilterMenuItem() {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier else {
            appFilterMenuItem.title = "App Filtering Unavailable"
            appFilterMenuItem.isEnabled = false
            appFilterMenuItem.representedObject = nil
            return
        }

        let name = app.localizedName ?? "Current App"
        appFilterMenuItem.isEnabled = true
        appFilterMenuItem.representedObject = bundleID

        if AppFilter.shared.isBlacklisted(bundleID) {
            appFilterMenuItem.title = "Enable in \(name)"
        } else {
            appFilterMenuItem.title = "Disable in \(name)"
        }
    }

    private func buildInstalledLayoutsMenu() -> NSMenu {
        let sub = NSMenu()
        let sourcesByLayout = InputSourceManager.shared.availableInputSourcesByLayout()
        let currentID = InputSourceManager.shared.currentInputSourceID()

        var added = false
        for layout in Layout.allCases {
            guard let sources = sourcesByLayout[layout], !sources.isEmpty else { continue }
            let layoutItem = NSMenuItem(title: layout.displayName, action: nil, keyEquivalent: "")
            let layoutMenu = NSMenu()
            for source in sources {
                let item = NSMenuItem(title: source.name, action: nil, keyEquivalent: "")
                item.toolTip = source.id
                if source.id == currentID {
                    item.state = .on
                }
                layoutMenu.addItem(item)
            }
            layoutItem.submenu = layoutMenu
            sub.addItem(layoutItem)
            added = true
        }

        if !added {
            let item = NSMenuItem(title: "No supported layouts found", action: nil, keyEquivalent: "")
            item.isEnabled = false
            sub.addItem(item)
        }

        return sub
    }

    private func refreshInstalledLayoutsMenu() {
        installedLayoutsMenuItem.submenu = buildInstalledLayoutsMenu()
    }

    private func refreshPermissionIndicators() {
        permissionMenuItems.forEach { menu.removeItem($0) }
        permissionMenuItems.removeAll()
        if let separator = permissionSeparatorItem {
            menu.removeItem(separator)
            permissionSeparatorItem = nil
        }

        var itemsToInsert: [NSMenuItem] = []

        if !Permissions.isAccessibilityGranted() {
            let item = NSMenuItem(
                title: "Grant Accessibility Permission…",
                action: #selector(openAccessibilityPermissionSettings),
                keyEquivalent: ""
            )
            item.target = self
            item.toolTip = "SwitchFix needs Accessibility access to monitor keyboard input and replace mistyped words."
            itemsToInsert.append(item)
        }

        if !Permissions.isInputMonitoringGranted() {
            let item = NSMenuItem(
                title: "Grant Input Monitoring Permission…",
                action: #selector(openInputMonitoringPermissionSettings),
                keyEquivalent: ""
            )
            item.target = self
            item.toolTip = "SwitchFix needs Input Monitoring access to observe keystrokes."
            itemsToInsert.append(item)
        }

        guard !itemsToInsert.isEmpty else {
            updateMenuBarTooltipForPermissions()
            return
        }

        for (index, item) in itemsToInsert.enumerated() {
            menu.insertItem(item, at: index)
        }
        let separator = NSMenuItem.separator()
        menu.insertItem(separator, at: itemsToInsert.count)

        permissionMenuItems = itemsToInsert
        permissionSeparatorItem = separator

        updateMenuBarTooltipForPermissions()
    }

    private func updateMenuBarTooltipForPermissions() {
        guard permissionMenuItems.isEmpty else {
            statusItem.button?.toolTip = "SwitchFix (missing permissions)"
            return
        }

        let hasConflict = SystemHotkeyConflicts.hasCapsLockConflict(
            revertHotkeyKeyCode: PreferencesManager.shared.revertHotkeyKeyCode
        )
        statusItem.button?.toolTip = hasConflict
            ? "SwitchFix (CapsLock conflict detected)"
            : "SwitchFix"
    }

    @objc private func openAccessibilityPermissionSettings() {
        Permissions.openAccessibilitySettings()
    }

    @objc private func openInputMonitoringPermissionSettings() {
        Permissions.openInputMonitoringSettings()
    }

    private func refreshSystemHotkeyConflictIndicator() {
        let hasConflict = SystemHotkeyConflicts.hasCapsLockConflict(
            revertHotkeyKeyCode: PreferencesManager.shared.revertHotkeyKeyCode
        )

        if hasConflict {
            if conflictMenuItem == nil {
                let item = NSMenuItem(
                    title: "Warning: CapsLock conflicts with macOS input switching",
                    action: nil,
                    keyEquivalent: ""
                )
                item.isEnabled = false
                item.toolTip = "CapsLock is configured both in SwitchFix (revert) and in macOS (input source switch)."

                let separator = NSMenuItem.separator()
                menu.insertItem(item, at: 0)
                menu.insertItem(separator, at: 1)
                conflictMenuItem = item
                conflictSeparatorItem = separator
            }
            statusItem.button?.toolTip = "SwitchFix (CapsLock conflict detected)"
        } else {
            if let item = conflictMenuItem {
                menu.removeItem(item)
                conflictMenuItem = nil
            }
            if let separator = conflictSeparatorItem {
                menu.removeItem(separator)
                conflictSeparatorItem = nil
            }
            statusItem.button?.toolTip = "SwitchFix"
        }
    }

    public func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu {
            refreshSystemHotkeyConflictIndicator()
            refreshPermissionIndicators()
            refreshAppFilterMenuItem()
            refreshInstalledLayoutsMenu()
            refreshModeMenu()
            
            // Refresh Launch at Login state
            if let item = menu.items.first(where: { $0.title == "Launch at Login" }) {
                item.state = PreferencesManager.shared.launchAtLogin ? .on : .off
            }
            
            // Refresh Enable state (title)
            enableMenuItem.title = PreferencesManager.shared.isEnabled ? "Disable" : "Enable"
            updateIcon()
        }
    }
}
