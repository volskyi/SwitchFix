import AppKit
import Carbon
import Core
import UI
import Utils

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var keyboardMonitor: KeyboardMonitor?
    private var inputEngine: InputEngine?
    private var captureState: CaptureStateStore?
    private var focusCoordinator: AccessibilityFocusCoordinator?
    private let inputSourceManager = InputSourceManager.shared
    private var observersRegistered = false
    private var readyLayouts: Set<Layout> = []
    private var previousLayout: Layout = .english
    private var previousInputSourceID = "unknown"
    private var frontmostBundleID: String?
    /// Last layout seen while each app was frontmost, keyed by bundle ID. Covers
    /// manual switches and SwitchFix's own corrections alike.
    private var layoutByApp: [String: Layout] = [:]
    private var revertGuard = LayoutRevertGuard()
    /// Set while SwitchFix re-applies a layout the system just reverted, so the
    /// resulting notification is not taken for a new intent.
    private var reassertInFlight = false

    private struct LauncherSession {
        let previousLayout: Layout
        let bundleID: String?
        let startedAt: Date
    }

    /// Open while the Spotlight panel is up after SwitchFix forced English.
    private var launcherSession: LauncherSession?
    /// Cmd+Space opens Spotlight before macOS 27 and the Siri AI panel from 27 on.
    private static let launcherBundleIDs: Set<String> = ["com.apple.Spotlight", "com.apple.campo"]
    private static let launcherSessionLifetime: TimeInterval = 600

    func applicationDidFinishLaunching(_ notification: Notification) {
        SwitchFixLog.app.notice("launched, pid=\(ProcessInfo.processInfo.processIdentifier)")
        // Create the status item shortly after launch completes. On macOS 26 the
        // menu bar is managed out-of-process (Control Center); creating the item
        // synchronously during launch can leave it without a slot (window parked
        // at (0,-22) with no window number) so it never appears in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.statusBarController = StatusBarController()
        }
        inputSourceManager.refreshCurrentInputSource()
        previousLayout = inputSourceManager.currentLayout()
        previousInputSourceID = inputSourceManager.currentInputSourceID()

        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        frontmostBundleID = frontmostApplication?.bundleIdentifier
        let initialPID = frontmostApplication?.processIdentifier ?? 0
        let initialAllowed = frontmostApplication?.bundleIdentifier.map {
            !AppFilter.shared.isBlacklisted($0)
        } ?? false
        let initialContext = InputContextSnapshot(
            epoch: 1,
            frontmostPID: initialPID,
            appAllowed: initialAllowed,
            layout: previousLayout,
            inputSourceID: previousInputSourceID,
            secureFocus: .unknown
        )
        let state = CaptureStateStore(
            context: initialContext,
            hotkeys: currentHotkeyConfiguration()
        )
        captureState = state

        let coordinator = AccessibilityFocusCoordinator(
            onFocusInvalidated: { [weak self] pid in
                self?.publishUnknownFocus(for: pid)
            },
            onResolved: { [weak self] resolution in
                self?.publishFocusResolution(resolution)
            }
        )
        focusCoordinator = coordinator

        let engine = InputEngine(
            captureState: state,
            initialContext: initialContext,
            preferences: currentPreferencesSnapshot(),
            selectedTextRequest: { [weak self] pid, epoch, completion in
                self?.focusCoordinator?.requestSelectedText(
                    pid: pid,
                    epoch: epoch,
                    completion: completion
                ) ?? completion(nil)
            }
        )
        engine.onFocusMayChange = { [weak self] pid, epoch in
            DispatchQueue.main.async {
                self?.focusCoordinator?.focusMayChange(pid: pid, epoch: epoch)
            }
        }
        inputEngine = engine
        inputSourceManager.setSelectionCallbacks(
            willSelect: { [weak self] layout, sourceID in
                self?.generatedLayoutSelectionWillBegin(layout: layout, sourceID: sourceID)
            },
            selectionFailed: { [weak self] in
                self?.generatedLayoutSelectionFailed()
            }
        )

        registerConfigurationObservers()
        registerMonitoringObservers()
        prepareDictionaries { [weak self] allowedLayouts in
            guard let self else { return }
            self.readyLayouts = allowedLayouts
            self.updateDetectionConfiguration(allowedLayouts: allowedLayouts)
            Permissions.ensureRequiredPermissions { [weak self] in
                self?.startMonitoringAndFocusObservation()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        focusCoordinator?.stop()
        keyboardMonitor?.stop()
    }

    private func prepareDictionaries(completion: @escaping (Set<Layout>) -> Void) {
        let installedLayouts = inputSourceManager.availableLayouts()
        DispatchQueue.global(qos: .utility).async {
            var readyLayouts: Set<Layout> = []
            var unavailable: [String] = []
            for layout in installedLayouts {
                if AutomaticDictionaryReadiness.prepare(layout) {
                    readyLayouts.insert(layout)
                } else {
                    unavailable.append(layout.rawValue)
                }
            }
        DispatchQueue.main.async {
            if !unavailable.isEmpty {
                SwitchFixLog.app.notice(
                    "automatic correction unavailable for layouts: \(unavailable.joined(separator: ", "))"
                )
            }
            completion(readyLayouts)
        }
        }
    }

    private func startMonitoringAndFocusObservation() {
        guard let state = captureState, let engine = inputEngine else { return }
        refreshFrontmostContext()
        let monitor = KeyboardMonitor(captureState: state)
        monitor.refreshInputTranslations()
        monitor.onInput = { [weak engine] input in
            engine?.enqueue(input)
        }
        monitor.setSpotlightShortcut(SpotlightShortcut.current())
        monitor.onShortcut = { [weak self] shortcut in
            self?.handleShortcut(shortcut)
        }
        keyboardMonitor = monitor

        guard monitor.start() else {
            SwitchFixLog.app.error("Monitoring failed to start (event tap creation failed)")
            return
        }
        let context = state.snapshot().context
        focusCoordinator?.observeApplication(pid: context.frontmostPID, epoch: context.epoch)
        SwitchFixLog.app.notice("monitoring started pid=\(context.frontmostPID) layout=\(context.layout.rawValue) appAllowed=\(context.appAllowed)")
    }

    private func registerConfigurationObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesDidUpdate),
            name: .preferencesDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appFilterDidUpdate),
            name: .appFilterDidChange,
            object: nil
        )
    }

    private func registerMonitoringObservers() {
        guard !observersRegistered else { return }
        observersRegistered = true
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeApplicationChanged(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(selectedInputSourceChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func activeApplicationChanged(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let state = captureState else {
            return
        }
        frontmostBundleID = application.bundleIdentifier
        launcherSession = nil
        revertGuard.reset()
        inputSourceManager.refreshCurrentInputSource()
        keyboardMonitor?.refreshInputTranslations()
        let layout = inputSourceManager.currentLayout()
        let sourceID = inputSourceManager.currentInputSourceID()
        previousLayout = layout
        previousInputSourceID = sourceID
        let allowed = application.bundleIdentifier.map {
            !AppFilter.shared.isBlacklisted($0)
        } ?? false
        let context = state.replaceContext(
            frontmostPID: application.processIdentifier,
            appAllowed: allowed,
            layout: layout,
            inputSourceID: sourceID,
            secureFocus: .unknown
        )
        inputEngine?.updateContext(context)
        updateDetectionConfiguration(allowedLayouts: readyLayouts)
        focusCoordinator?.observeApplication(pid: context.frontmostPID, epoch: context.epoch)
        SwitchFixLog.app.notice(
            "frontmost changed pid=\(context.frontmostPID) bundle=\(application.bundleIdentifier ?? "nil") allowed=\(allowed) layout=\(layout.rawValue)"
        )
        restoreRememberedLayout(for: application.bundleIdentifier, current: layout)
    }

    private func restoreRememberedLayout(for bundleID: String?, current: Layout) {
        guard PreferencesManager.shared.rememberLayoutPerApp, let bundleID else { return }
        guard let remembered = layoutByApp[bundleID] else {
            layoutByApp[bundleID] = current
            return
        }
        guard remembered != current else { return }
        SwitchFixLog.app.notice("restoring layout \(remembered.rawValue) for \(bundleID)")
        // Goes through the generated-selection path, so the resulting
        // notification is not mistaken for a manual switch.
        inputSourceManager.switchTo(remembered)
    }

    @objc private func selectedInputSourceChanged() {
        guard let state = captureState else { return }
        let oldLayout = previousLayout
        let oldSourceID = previousInputSourceID
        inputSourceManager.refreshCurrentInputSource()
        keyboardMonitor?.refreshInputTranslations()
        let newLayout = inputSourceManager.currentLayout()
        let newSourceID = inputSourceManager.currentInputSourceID()
        let expectedGeneratedSelection = inputSourceManager.consumeExpectedSelection(sourceID: newSourceID)
        previousLayout = newLayout
        previousInputSourceID = newSourceID
        // While Spotlight is up the forced English belongs to Spotlight, not
        // to the app underneath it.
        if let bundleID = frontmostBundleID, launcherSession == nil {
            layoutByApp[bundleID] = newLayout
        }

        let current = state.snapshot().context
        guard oldSourceID != newSourceID || oldLayout != newLayout else { return }
        SwitchFixLog.app.notice(
            "layout changed old=\(oldLayout.rawValue) new=\(newLayout.rawValue) generated=\(expectedGeneratedSelection)"
        )

        let ownReassert = expectedGeneratedSelection && reassertInFlight
        if ownReassert { reassertInFlight = false }
        let decision = revertGuard.observe(
            fromSourceID: oldSourceID,
            toSourceID: newSourceID,
            toLayout: newLayout,
            bundleID: frontmostBundleID,
            now: DispatchTime.now().uptimeNanoseconds,
            ownReassert: ownReassert,
            secureInput: IsSecureEventInputEnabled()
        )
        if case .reassert(let intended) = decision {
            SwitchFixLog.app.notice(
                "system reverted layout to \(newLayout.rawValue) right after a switch, re-selecting \(intended.rawValue)"
            )
            // The revert is not the user's doing: keep the buffered word as is
            // instead of converting it as handleLayoutChange would.
            let context = state.replaceContext(
                frontmostPID: current.frontmostPID,
                appAllowed: current.appAllowed,
                layout: newLayout,
                inputSourceID: newSourceID,
                secureFocus: current.secureFocus
            )
            inputEngine?.handleGeneratedLayoutContext(context)
            reassertInFlight = true
            if !inputSourceManager.switchTo(intended) {
                reassertInFlight = false
            }
            updateDetectionConfiguration(allowedLayouts: readyLayouts)
            return
        }
        let context = state.replaceContext(
            frontmostPID: current.frontmostPID,
            appAllowed: current.appAllowed,
            layout: newLayout,
            inputSourceID: newSourceID,
            secureFocus: expectedGeneratedSelection ? .unknown : current.secureFocus
        )
        let fromVariant = inputSourceManager.ukrainianVariant(forInputSourceID: oldSourceID)
            ?? inputSourceManager.preferredUkrainianVariant()
        let toVariant = inputSourceManager.ukrainianVariant(forInputSourceID: newSourceID)
            ?? inputSourceManager.preferredUkrainianVariant()
        if expectedGeneratedSelection {
            inputEngine?.handleGeneratedLayoutContext(context)
            focusCoordinator?.focusMayChange(pid: context.frontmostPID, epoch: context.epoch)
        } else {
            inputEngine?.handleLayoutChange(
                from: oldLayout,
                to: newLayout,
                context: context,
                fromVariant: fromVariant,
                toVariant: toVariant
            )
        }
        updateDetectionConfiguration(allowedLayouts: readyLayouts)
    }

    // MARK: - Spotlight

    private func handleShortcut(_ shortcut: KeyboardMonitor.ShortcutEvent) {
        if let session = launcherSession,
           Date().timeIntervalSince(session.startedAt) > Self.launcherSessionLifetime {
            launcherSession = nil
        }
        switch shortcut {
        case .spotlight:
            if launcherSession != nil, Self.isLauncherPanelVisible() {
                // This press closes Spotlight.
                scheduleLauncherCheck()
            } else {
                beginLauncherSession()
            }
        case .escape, .returnKey, .mouseDown:
            if launcherSession != nil {
                scheduleLauncherCheck()
            }
        }
    }

    private func beginLauncherSession() {
        guard PreferencesManager.shared.englishInSpotlight,
              inputSourceManager.availableLayouts().contains(.english) else { return }
        inputSourceManager.refreshCurrentInputSource()
        let previous = inputSourceManager.currentLayout()
        launcherSession = LauncherSession(
            previousLayout: previous,
            bundleID: frontmostBundleID,
            startedAt: Date()
        )
        guard previous != .english else { return }
        SwitchFixLog.app.notice("Spotlight opened, switching \(previous.rawValue) -> english")
        inputSourceManager.switchTo(.english)
    }

    /// Esc can clear the query without closing the panel, and a click may land
    /// inside it, so restore only once the panel is actually gone. Its closing
    /// animation takes about half a second, hence the polling.
    private func scheduleLauncherCheck(attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, let session = self.launcherSession else { return }
            if Self.isLauncherPanelVisible() {
                if attempt < 10 { self.scheduleLauncherCheck(attempt: attempt + 1) }
                return
            }
            self.launcherSession = nil
            guard session.bundleID == self.frontmostBundleID else { return }
            if let bundleID = session.bundleID {
                self.layoutByApp[bundleID] = session.previousLayout
            }
            self.inputSourceManager.refreshCurrentInputSource()
            guard self.inputSourceManager.currentLayout() != session.previousLayout else { return }
            SwitchFixLog.app.notice("Spotlight closed, restoring \(session.previousLayout.rawValue)")
            self.inputSourceManager.switchTo(session.previousLayout)
        }
    }

    private static func isLauncherPanelVisible() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return false
        }
        return windows.contains { window in
            guard (window[kCGWindowLayer as String] as? Int ?? 0) > 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
                return false
            }
            return launcherBundleIDs.contains(bundleID)
        }
    }

    private func generatedLayoutSelectionWillBegin(layout: Layout, sourceID: String) {
        guard let state = captureState else { return }
        let current = state.snapshot().context
        let context = state.replaceContext(
            frontmostPID: current.frontmostPID,
            appAllowed: current.appAllowed,
            layout: layout,
            inputSourceID: sourceID,
            secureFocus: .unknown
        )
        inputEngine?.handleGeneratedLayoutContext(context)
    }

    private func generatedLayoutSelectionFailed() {
        inputSourceManager.refreshCurrentInputSource()
        guard let state = captureState else { return }
        let current = state.snapshot().context
        let context = state.replaceContext(
            frontmostPID: current.frontmostPID,
            appAllowed: current.appAllowed,
            layout: inputSourceManager.currentLayout(),
            inputSourceID: inputSourceManager.currentInputSourceID(),
            secureFocus: .unknown
        )
        inputEngine?.updateContext(context)
        DispatchQueue.main.async { [weak self] in
            self?.focusCoordinator?.focusMayChange(pid: context.frontmostPID, epoch: context.epoch)
        }
    }

    @objc private func preferencesDidUpdate() {
        SwitchFixLog.preferences.notice(
            "preferences updated enabled=\(PreferencesManager.shared.isEnabled) mode=\(PreferencesManager.shared.correctionMode.rawValue)"
        )
        captureState?.updateHotkeys(currentHotkeyConfiguration())
        inputEngine?.updatePreferences(currentPreferencesSnapshot())
        keyboardMonitor?.setSpotlightShortcut(SpotlightShortcut.current())
        if !PreferencesManager.shared.englishInSpotlight {
            launcherSession = nil
        }
    }

    @objc private func appFilterDidUpdate() {
        guard let state = captureState else { return }
        let current = state.snapshot().context
        let application = NSRunningApplication(processIdentifier: current.frontmostPID)
        let allowed = application?.bundleIdentifier.map {
            !AppFilter.shared.isBlacklisted($0)
        } ?? false
        guard allowed != current.appAllowed else { return }
        let context = state.replaceContext(
            frontmostPID: current.frontmostPID,
            appAllowed: allowed,
            layout: current.layout,
            inputSourceID: current.inputSourceID,
            secureFocus: current.secureFocus
        )
        inputEngine?.updateContext(context)
    }

    private func publishUnknownFocus(for pid: pid_t) -> UInt64? {
        guard let state = captureState,
              state.snapshot().context.frontmostPID == pid else {
            return nil
        }
        let context = state.invalidateFocus()
        inputEngine?.updateContext(context)
        return context.epoch
    }

    private func refreshFrontmostContext() {
        guard let state = captureState,
              let application = NSWorkspace.shared.frontmostApplication else {
            return
        }
        inputSourceManager.refreshCurrentInputSource()
        let layout = inputSourceManager.currentLayout()
        let sourceID = inputSourceManager.currentInputSourceID()
        previousLayout = layout
        previousInputSourceID = sourceID
        let allowed = application.bundleIdentifier.map {
            !AppFilter.shared.isBlacklisted($0)
        } ?? false
        let context = state.replaceContext(
            frontmostPID: application.processIdentifier,
            appAllowed: allowed,
            layout: layout,
            inputSourceID: sourceID,
            secureFocus: .unknown
        )
        inputEngine?.updateContext(context)
    }

    private func publishFocusResolution(_ resolution: AccessibilityFocusResolution) {
        guard let state = captureState else { return }
        let secureFocus: SecureFocusState
        switch resolution.state {
        case .unknown: secureFocus = .unknown
        case .secure: secureFocus = .secure
        case .notSecure: secureFocus = .notSecure
        }
        guard let context = state.resolveFocus(
            secureFocus,
            frontmostPID: resolution.pid,
            epoch: resolution.epoch
        ) else {
            return
        }
        SwitchFixLog.app.debug("focus resolved pid=\(resolution.pid) state=\(String(describing: secureFocus))")
        inputEngine?.updateContext(context)
    }

    private func updateDetectionConfiguration(allowedLayouts: Set<Layout>) {
        let currentLayout = inputSourceManager.currentLayout()
        let preferredVariant = inputSourceManager.preferredUkrainianVariant()
        let currentVariant = currentLayout == .ukrainian
            ? inputSourceManager.currentUkrainianVariant() ?? preferredVariant
            : preferredVariant
        inputEngine?.updateDetectionConfiguration(
            allowedLayouts: allowedLayouts,
            ukrainianFromVariant: currentVariant,
            ukrainianToVariant: preferredVariant
        )
    }

    private func currentPreferencesSnapshot() -> InputPreferencesSnapshot {
        let mode: InputCorrectionMode
        switch PreferencesManager.shared.correctionMode {
        case .automatic: mode = .automatic
        case .hotkey: mode = .hotkey
        case .layoutSwitch: mode = .layoutSwitch
        }
        return InputPreferencesSnapshot(
            isEnabled: PreferencesManager.shared.isEnabled,
            correctionMode: mode
        )
    }

    private func currentHotkeyConfiguration() -> HotkeyConfiguration {
        HotkeyConfiguration(
            hotkeyKeyCode: PreferencesManager.shared.hotkeyKeyCode,
            hotkeyModifiers: PreferencesManager.shared.hotkeyModifiers,
            revertHotkeyKeyCode: PreferencesManager.shared.revertHotkeyKeyCode,
            revertHotkeyModifiers: PreferencesManager.shared.revertHotkeyModifiers
        )
    }

}
