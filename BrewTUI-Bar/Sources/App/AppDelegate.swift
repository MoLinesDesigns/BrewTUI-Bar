import AppKit
import ServiceManagement
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private static let isRunningForPreviews =
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" ||
        ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PLAYGROUNDS"] == "1" ||
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    private static let didAutoRegisterLoginItemKey = "didAutoRegisterLoginItem"
    private static let popoverSize = NSSize(width: 340, height: 420)

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private let appState = AppState()
    private let scheduler = SchedulerService()
    private let appearancePreferences = AppearancePreferences.shared
    // Side-effect: BadgePreferences reads UserDefaults in its init, so the
    // UserDefaults phase of the legacy migrator must run before that read.
    // The Login Item phase runs later from applicationDidFinishLaunching
    // (SMAppService needs an initialised NSApp).
    private let badgePreferences: BadgePreferences = {
        LegacyMigrator.migrateUserDefaultsIfNeeded()
        return BadgePreferences()
    }()
    private var badgeTimer: Timer?
    private var blinkTimer: Timer?
    private var tLayerVisible = true
    private var launchTask: Task<Void, Never>?
    private var hostingController: NSHostingController<LocalizedContent<PopoverView>>?
    private var popoverPresentationID: UUID?
    // Red de seguridad sobre `.transient`: en algunos escenarios (popover con
    // foco forzado vía `makeKey()`, tasks largos corriendo, sheet de Settings
    // dejando foco residual) el cierre automático en click fuera no dispara.
    // Este monitor lo garantiza sin tocar el subprocess de brew — `performClose`
    // solo oculta la UI; los Tasks viven en AppState y siguen ejecutándose.
    private var clickOutsideMonitor: Any?
    /// Centred detail window opened from a row of the outdated list. Retained
    /// here because nothing else owns it: the app has no window scene and the
    /// popover is not its parent.
    private var packageDetailWindow: NSWindow?
    /// Manager window (services, inventory, history, snapshots, profiles,
    /// maintenance). Its `ManagerState` outlives the window on purpose: closing
    /// and reopening should not re-walk the Cellar and re-read every snapshot.
    private var managerWindow: NSWindow?
    private var managerState: ManagerState?
    private var reduceMotionObserver: (any NSObjectProtocol)?

    var settingsView: some View {
        LocalizedContent { [scheduler, appState, badgePreferences, appearancePreferences] in
            SettingsView(
                scheduler: scheduler,
                appState: appState,
                badgePreferences: badgePreferences,
                appearancePreferences: appearancePreferences,
                onClose: { NSApp.keyWindow?.performClose(nil) }
            )
        }
        .preferredColorScheme(appearancePreferences.mode == .system ? nil : (appearancePreferences.mode == .dark ? .dark : .light))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningForPreviews else { return }

        appearancePreferences.onChange = { [weak self] in
            self?.applyAppearance()
        }
        applyAppearance()

        // Install crash reporter as early as possible so NSException handlers
        // catch failures during the rest of launch. No-op if not configured.
        CrashReporter.install()

        // Phase 2 of the legacy migrator — UserDefaults already migrated in
        // the stored-property init. SMAppService needs NSApp running, so the
        // Login Item re-register happens here.
        LegacyMigrator.completePendingLoginItemMigration()

        launchTask = Task {
            // The required-CLI alert is the one case where we terminate, so it
            // runs before anything is built.
            guard await checkBrewTUIBarInstalled() else {
                showBrewTUIBarRequired()
                return
            }

            // Build the status item BEFORE the non-blocking alerts below.
            // Without it the app has no Dock icon (LSUIElement) and no menu bar
            // presence, so an alert that ends up behind another window leaves
            // the user with no surface at all to reach it — the app just looks
            // like it never launched.
            setupStatusItem()
            setupPopover()
            setupNotificationActions()

            // Cross-platform version contract: warn (non-blocking) when the
            // installed BrewTUI-Bar drifts from the brewtui-bar CLI. License
            // decryption may still work today, but skew has bitten us before
            // (HKDF schema bump). Continue to license check either way.
            let versionStatus = await VersionChecker.check()
            if case let .mismatch(brewTUIBar, brewBar) = versionStatus {
                showVersionMismatch(brewTUIBar: brewTUIBar, brewBar: brewBar)
            }

            // Check Pro license. Attempt silent auto-revalidation before denying
            // Pro — stale lastValidatedAt or benign clock skew self-heals when
            // the API is reachable, without surfacing a blocking alert.
            var licenseStatus = LicenseChecker.checkLicense()
            if let recoverable = LicenseChecker.recoverableLicense() {
                let shouldRefresh = switch licenseStatus {
                case .expired: true
                case .pro: LicenseChecker.needsRevalidation(for: recoverable)
                default: false
                }
                if shouldRefresh, await LicenseRevalidator.revalidateIfNeeded() {
                    licenseStatus = LicenseChecker.checkLicense()
                }
            }

            switch licenseStatus {
            case .pro:
                appState.canUpgrade = true
                autoRegisterLoginItemIfNeeded()
                // future: surface DegradationLevel.warning/.limited in UI
            case .expired:
                appState.canUpgrade = false
                // Only alert when the license is genuinely gone/revoked — not when
                // offline degradation blocked Pro but the subscription may still be valid.
                if LicenseChecker.recoverableLicense() == nil {
                    showLicenseExpired()
                }
                // Continue in degraded mode — app stays open without Pro badge
            case .notFound:
                appState.canUpgrade = false
                // No alert, no terminate. PopoverView renders freeTierView
                // when licenseSummary.tier == .basic && !wasEverActive.
            }

            // Snapshot the license for the popover tier badge + Settings panel.
            // Built from the same value `checkLicense()` returned so we never
            // re-decode the file.
            appState.licenseSummary = LicenseSummary(from: licenseStatus)
            // Surface the BrewTUI-Bar CLI version alongside BrewTUI-Bar's in the
            // About section. Reused from VersionChecker so we do not spawn
            // a second `BrewTUI-Bar --version` process at launch.
            if case let .match(version) = versionStatus {
                appState.brewTUIBarCliVersion = version
            } else if case let .mismatch(brewTUIBar, _) = versionStatus {
                appState.brewTUIBarCliVersion = brewTUIBar
            }

            appState.onRefreshComplete = { [weak self] in
                self?.updateBadge()
            }
            appState.onShowPackageDetail = { [weak self] package in
                self?.showPackageDetail(for: package)
            }
            appState.onShowManager = { [weak self] section in
                self?.showManagerWindow(section: section)
            }
            // Publish the live store to App Intents. Must happen before the
            // first refresh so a shortcut that launched the app cold does not
            // time out waiting for it.
            IntentBridge.register(appState)
            badgePreferences.onChange = { [weak self] in
                self?.updateBadge()
            }

            scheduler.start(state: appState)
            await appState.refresh()

            // Load cached CVE alerts on launch (no network, just cache)
            let cachedAlerts = await SecurityMonitor.shared.loadCachedAlerts()
            appState.updateCVEAlerts(cachedAlerts)

            // Check sync activity on launch
            let hasSyncActivity = await SyncMonitor.shared.checkForSyncActivity()
            let machineCount = await SyncMonitor.shared.getKnownMachineCount()
            appState.updateSyncStatus(hasActivity: hasSyncActivity, machineCount: machineCount)

            // Listen for actions performed in the BrewTUI-Bar so the popover
            // reflects them immediately and shows a friendly status banner.
            LastActionMonitor.shared.start { [weak self] action in
                guard let self else { return }
                self.appState.applyLastAction(action)
            }

            updateBadge()
            observeReduceMotionChanges()
            openLaunchArgumentSurface()

            badgeTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.updateBadge() }
            }
        }
    }

    /// Repaints the menu bar when the user flips "Reduce Motion" while the app
    /// is running, so the indicator switches between blinking and the static
    /// count badge without needing a relaunch.
    private func observeReduceMotionChanges() {
        reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateBadge() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        launchTask?.cancel()
        launchTask = nil
        appState.onRefreshComplete = nil
        appState.onShowPackageDetail = nil
        appState.onShowManager = nil
        closePackageDetailWindow()
        closeManagerWindow()
        badgeTimer?.invalidate()
        badgeTimer = nil
        stopOutdatedBlink()
        scheduler.stop()
        LastActionMonitor.shared.stop()
        removeClickOutsideMonitor()
        if let reduceMotionObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver)
            self.reduceMotionObserver = nil
        }
    }

    // MARK: - Login item

    /// Registers BrewTUI-Bar as a login item the first time it runs as Pro.
    /// Honors the user's choice afterwards: if they later disable it in Settings,
    /// we won't re-register on subsequent launches.
    private func autoRegisterLoginItemIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.didAutoRegisterLoginItemKey) else { return }

        do {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
            defaults.set(true, forKey: Self.didAutoRegisterLoginItemKey)
        } catch {
            // Non-fatal: user can enable manually from Settings later.
            // Don't set the flag so we retry on next launch.
        }
    }

    // MARK: - BrewTUI-Bar dependency check

    private func checkBrewTUIBarInstalled() async -> Bool {
        let paths = [
            "/usr/local/bin/BrewTUI-Bar",
            "/opt/homebrew/bin/BrewTUI-Bar",
            "\(NSHomeDirectory())/.npm/bin/BrewTUI-Bar",
            "/usr/local/bin/brewtui-bar",
            "/opt/homebrew/bin/brewtui-bar",
            "\(NSHomeDirectory())/.npm/bin/brewtui-bar",
        ]

        // Check known paths
        for path in paths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return true
            }
        }

        // Fallback: check via shell PATH (non-blocking via terminationHandler)
        for commandName in ["BrewTUI-Bar", "brewtui-bar"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/which")
            process.arguments = [commandName]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            do {
                let found = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
                    process.terminationHandler = { proc in
                        cont.resume(returning: proc.terminationStatus == 0)
                    }
                    do {
                        try process.run()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
                if found { return true }
            } catch {
                continue
            }
        }
        return false
    }

    /// Blocking alert shown when the `brewtui-bar` CLI is missing. The app
    /// cannot run without it, so both buttons quit — but the copy button now
    /// says so. It used to read "Copy Install Command", which promised a
    /// harmless action and then terminated anyway.
    ///
    /// Deliberately not a retry loop: re-showing the alert until the CLI
    /// appears traps the user, because `activateForAlert` pulls focus back on
    /// every iteration and they can never reach a terminal to run the command
    /// they just copied.
    private func showBrewTUIBarRequired() {
        let alert = NSAlert()
        alert.messageText = String(localized: "The brewtui-bar CLI is required")
        alert.informativeText = String(localized: "BrewTUI-Bar needs the brewtui-bar command line tool.\n\nInstall it with:\n  npm install -g brewtui-bar\n\nThen open BrewTUI-Bar again.")
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "Copy Command and Quit"))
        alert.addButton(withTitle: String(localized: "Quit"))

        activateForAlert()
        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("npm install -g brewtui-bar", forType: .string)
        }

        NSApp.terminate(nil)
    }

    /// Brings the app forward before a modal alert. As an `LSUIElement` agent
    /// we own no Dock icon and, early in launch, no status item either, so an
    /// alert raised while another app is frontmost can end up behind it with
    /// nothing for the user to click on to surface it again.
    private func activateForAlert() {
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showVersionMismatch(brewTUIBar: String, brewBar: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "BrewTUI-Bar version mismatch")
        let template = String(
            localized: "BrewTUI-Bar %@ is out of sync with the brewtui-bar CLI %@. They must match for license decryption and updates.\n\nRun this in the terminal:\n\n  brewtui-bar install-brewtui-bar --force"
        )
        alert.informativeText = String(format: template, brewBar, brewTUIBar)
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Copy Update Command"))
        alert.addButton(withTitle: String(localized: "Continue Anyway"))

        activateForAlert()
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("brewtui-bar install-brewtui-bar --force", forType: .string)
        }
    }

    private func showLicenseExpired() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Pro license expired")
        alert.informativeText = String(
            localized: "Your Pro license has expired or needs revalidation.\n\nRun `brewtui-bar revalidate` in the terminal, or renew your subscription.\n\nThe app will continue in basic mode."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Continue"))
        activateForAlert()
        alert.runModal()
    }

    private func applyAppearance() {
        let appearance = appearancePreferences.mode.appearance
        NSApp.appearance = appearance
        // NSPopover has its own appearance rather than inheriting NSApp's.
        // Nil restores live system appearance changes on every surface.
        popover?.appearance = appearance
        hostingController?.view.appearance = appearance
        for window in [popover?.contentViewController?.view.window, packageDetailWindow, managerWindow].compactMap({ $0 }) {
            window.appearance = appearance
            window.attachedSheet?.appearance = appearance
        }
    }

    // MARK: - Status item

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            let icon = MenuBarIconComposer.fullIcon()
            button.image = icon
            button.image?.accessibilityDescription = String(localized: "BrewTUI-Bar")
            button.imagePosition = .imageLeft
            button.title = ""
            button.action = #selector(statusItemClicked)
            button.target = self
            // Right-click opens the quick menu instead of the popover. Without
            // this the button only reports left clicks and the secondary menu
            // would never fire.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.appearance = appearancePreferences.mode.appearance
        popover.contentSize = Self.popoverSize
        popover.behavior = .transient
        // Delegate is required to learn about `.transient` auto-closes
        // (click outside, focus loss) — without it `clickOutsideMonitor`
        // leaks past the popover lifecycle and fires phantom closePopover()
        // calls on the next external click. See popoverDidClose below.
        popover.delegate = self
        // The hostingController is created fresh on every show in
        // togglePopover(), not here. Reusing the same controller across
        // shows leaves a stale SwiftUI tree + window-responder chain
        // after a sheet dismiss: buttons render but mouse events never
        // reach them. See togglePopover for the rationale.
    }

    /// Whether outdated packages should be surfaced at all. Independent from
    /// *how* they are surfaced — see `shouldAnimateOutdatedIndicator`.
    private func shouldShowOutdatedIndicator() -> Bool {
        appState.outdatedCount > 0 && badgePreferences.showOutdated
    }

    /// Blinking is the default presentation, but it is suppressed under
    /// "Reduce Motion". Previously the blink was the *only* channel for
    /// outdated packages, so a user who wanted it to stop had to turn the
    /// indicator off entirely and lose the signal. When we don't animate we
    /// fall back to a static count badge, the same treatment CVE and sync get.
    private func shouldAnimateOutdatedIndicator() -> Bool {
        guard shouldShowOutdatedIndicator(), !showsAutoInstallIcon,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        // Auto-install can finish with pinned packages still listed. Keep
        // their count visible without blinking the glyph as if work remained.
        return !appState.autoInstallEnabled || appState.visibleOutdatedPackages.contains { !$0.pinned }
    }

    private var showsAutoInstallIcon: Bool {
        appState.isAutoInstalling || appState.autoInstallSucceededRecently
    }

    private func syncOutdatedBlink() {
        if shouldAnimateOutdatedIndicator() {
            guard blinkTimer == nil else { return }
            tLayerVisible = true
            blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.tLayerVisible.toggle()
                    self.updateStatusItemIcon()
                }
            }
        } else {
            stopOutdatedBlink()
        }
    }

    private func stopOutdatedBlink() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        tLayerVisible = true
    }

    private func updateStatusItemIcon() {
        guard let button = statusItem.button else { return }

        let icon: NSImage?
        if showsAutoInstallIcon {
            icon = MenuBarIconComposer.autoInstallIcon()
        } else if shouldAnimateOutdatedIndicator() {
            icon = MenuBarIconComposer.layeredIcon(showT: tLayerVisible, appearance: button.effectiveAppearance)
        } else {
            icon = MenuBarIconComposer.fullIcon()
        }
        icon?.accessibilityDescription = statusItemAccessibilityDescription()
        button.image = icon
    }

    private func statusItemAccessibilityDescription() -> String {
        let outdated = appState.outdatedCount
        let cve = appState.criticalCveCount
        let sync = appState.syncActivity

        var parts: [String] = []
        if appState.isAutoInstalling {
            parts.append(String(localized: "Installing updates automatically…"))
        } else if appState.autoInstallSucceededRecently {
            parts.append(String(localized: "Automatically updated packages"))
        }
        if outdated > 0, badgePreferences.showOutdated {
            parts.append(String(format: String(localized: "%lld outdated packages"), outdated))
        }
        if cve > 0, badgePreferences.showCVE { parts.append("\(cve) CVE") }
        if sync, badgePreferences.showSync { parts.append(String(localized: "Sync active")) }

        if parts.isEmpty {
            return String(localized: "BrewTUI-Bar")
        }
        return String(format: String(localized: "BrewTUI-Bar — %@"), parts.joined(separator: ", "))
    }

    private func updateBadge() {
        guard let button = statusItem.button else { return }

        let cve = appState.criticalCveCount
        let sync = appState.syncActivity

        // Outdated packages are surfaced by blinking the T layer in the icon,
        // or — when motion is suppressed — by a static count badge so the
        // signal survives without animation. CVE and sync keep compact text
        // badges beside the glyph.
        var parts: [String] = []
        if !showsAutoInstallIcon, shouldShowOutdatedIndicator(), !shouldAnimateOutdatedIndicator() {
            parts.append("\(appState.outdatedCount)↑")
        }
        if cve > 0, badgePreferences.showCVE { parts.append("\(cve)⚠") }
        if sync, badgePreferences.showSync { parts.append("⟳") }

        let menuFont = NSFont.menuBarFont(ofSize: NSFont.systemFontSize(for: .small))
        let attributed = NSMutableAttributedString()
        for (idx, part) in parts.enumerated() {
            if idx > 0 {
                attributed.append(NSAttributedString(string: " ", attributes: [.font: menuFont]))
            }
            attributed.append(NSAttributedString(string: part, attributes: [.font: menuFont]))
        }
        if attributed != button.attributedTitle {
            button.attributedTitle = attributed
        }

        syncOutdatedBlink()
        updateStatusItemIcon()
    }

    @objc private func statusItemClicked() {
        guard let button = statusItem.button else { return }
        let isRightClick = NSApp.currentEvent.map { event in
            event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        } ?? false
        if isRightClick {
            showQuickMenu(from: button)
        } else {
            togglePopover()
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }

        if popover.isShown {
            closePopover()
        } else {
            // Recreate the hostingController on every show. Reusing the
            // same controller across shows means the same NSView tree is
            // re-attached to whatever NSWindow NSPopover hands us, and after
            // a `.sheet` dismissal the responder chain on that view can
            // stay broken even when makeKey() succeeds — buttons render
            // but mouse events never reach the SwiftUI handlers. A fresh
            // controller forces NSPopover to wire up a fresh view hierarchy,
            // which always gets a clean event routing path. The cost is
            // resetting `@State` (showSettings / showNewPackages), which
            // is desirable: those sheets shouldn't survive a popover close.
            presentPopover(from: button)
        }
    }

    /// Builds a fresh hosting controller and shows the popover. Split out of
    /// `togglePopover` so the notification actions and the quick menu can open
    /// it without going through a click.
    private func presentPopover(from button: NSStatusBarButton) {
        let anchor = button.window?.convertToScreen(button.convert(button.bounds, to: nil))
        let bottom = button.window?.screen?.visibleFrame.minY
        // AppKit adds the arrow and frame around the content size. Leave
        // room for both so it keeps the popover anchored above the report.
        let availableHeight = if let anchor, let bottom {
            max(1, floor(anchor.minY - bottom - 32))
        } else {
            Self.popoverSize.height
        }
        let baseHeight = min(Self.popoverSize.height, availableHeight * 0.85)
        let reportHeightLimit = availableHeight - baseHeight
        let presentationID = UUID()
        popoverPresentationID = presentationID
        let controller = NSHostingController(
            rootView: LocalizedContent { [weak self, appState, scheduler, badgePreferences] in
                PopoverView(
                    appState: appState,
                    scheduler: scheduler,
                    badgePreferences: badgePreferences,
                    autoInstallReportHeightLimit: reportHeightLimit,
                    onAutoInstallReportHeightChange: { [weak self] height in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.popover.isShown,
                                  self.popoverPresentationID == presentationID else { return }
                            let size = NSSize(width: Self.popoverSize.width, height: baseHeight + min(height, reportHeightLimit))
                            if self.popover.contentSize != size { self.popover.contentSize = size }
                        }
                    }
                )
            }
        )
        controller.sizingOptions = []
        controller.view.appearance = appearancePreferences.mode.appearance
        hostingController = controller
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: Self.popoverSize.width, height: baseHeight)

        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        Task { await appState.refreshServices() }
        // Arranca la caducidad del banner: mientras el popover está
        // cerrado el aviso espera en vez de expirar sin que nadie lo vea.
        appState.popoverVisible = true
        // Defer makeKey() one runloop tick. Calling it synchronously
        // after popover.show() races NSPopover's own window-keying:
        // in some scenarios (reopen after a sheet dismiss, reopen
        // long after a previous show) the synchronous call silently
        // no-ops and the popover stays non-key, which kills mouse
        // event delivery to SwiftUI controls inside it.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.popover.isShown else { return }
            self.popover.contentViewController?.view.window?.makeKey()
        }
        installClickOutsideMonitor()
    }

    // MARK: - Quick menu

    /// Right-click menu on the status item: the actions people repeat, without
    /// opening the popover at all. This is the "platform surface" a Notification
    /// Centre widget would have provided, minus the sandboxed extension, the
    /// App Group and the Developer ID profile churn it would have cost.
    private func showQuickMenu(from button: NSStatusBarButton) {
        closePopover()
        let menu = NSMenu()

        let outdated = appState.outdatedCount
        let statusTitle = outdated == 0
            ? String(localized: "Everything is up to date")
            : String(format: String(localized: "%lld updates available"), Int64(outdated))
        let statusLine = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let open = NSMenuItem(title: String(localized: "Open BrewTUI-Bar"), action: #selector(menuOpenPopover), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        let refresh = NSMenuItem(title: String(localized: "Check for updates"), action: #selector(menuRefresh), keyEquivalent: "r")
        refresh.target = self
        refresh.isEnabled = !appState.isLoading
        menu.addItem(refresh)

        if appState.canUpgrade, outdated > 0 {
            let upgrade = NSMenuItem(title: String(localized: "Upgrade All"), action: #selector(menuUpgradeAll), keyEquivalent: "")
            upgrade.target = self
            menu.addItem(upgrade)
        }

        menu.addItem(.separator())
        for section in ManagerState.Section.allCases {
            let item = NSMenuItem(title: section.title, action: #selector(menuOpenManager(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = section.rawValue
            item.image = NSImage(systemSymbolName: section.systemImage, accessibilityDescription: nil)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: String(localized: "Quit"), action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func menuOpenPopover() {
        showPopover()
    }

    @objc private func menuRefresh() {
        Task { await appState.refresh(force: true) }
    }

    @objc private func menuUpgradeAll() {
        Task { await appState.upgradeAll() }
    }

    @objc private func menuOpenManager(_ sender: NSMenuItem) {
        let section = (sender.representedObject as? String)
            .flatMap(ManagerState.Section.init(rawValue:)) ?? .services
        showManagerWindow(section: section)
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    private func closePopover() {
        removeClickOutsideMonitor()
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    // MARK: - Package detail window

    /// Opens (or re-opens) the centred detail window for `package`.
    ///
    /// The package is captured **by value** in the SwiftUI view: the refresh
    /// that follows a successful upgrade drops it from
    /// `appState.outdatedPackages`, so a window that looked it up by name would
    /// blank out at exactly the wrong moment.
    private func showPackageDetail(for package: OutdatedPackage) {
        // Always start from a fresh window. The view holds its package as a
        // `let`, so reusing the existing one would keep showing the previous
        // package's data — and its `@State` (loaded info, auto-close
        // countdown) would carry over too.
        closePackageDetailWindow()

        let controller = NSHostingController(
            rootView: LocalizedContent { [appState, weak self] in
                PackageDetailView(
                    package: package,
                    appState: appState,
                    onClose: { [weak self] in self?.closePackageDetailWindow() }
                )
            }
        )
        let window = NSWindow(contentViewController: controller)
        window.appearance = appearancePreferences.mode.appearance
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.title = package.name
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        // `fullSizeContentView` + a transparent titlebar draws the traffic
        // light straight on top of the header icon. The footer carries a
        // Cerrar/Close button and Esc works, so the standard button just goes.
        // `.closable` stays in the mask so programmatic closes keep working.
        window.standardWindowButton(.closeButton)?.isHidden = true
        window.backgroundColor = .clear
        window.isOpaque = false
        // Code-created NSWindows default to releasing themselves on close; with
        // a strong reference here that turns every close into a dangling
        // pointer. The delegate below clears the reference instead.
        window.isReleasedWhenClosed = false
        window.delegate = self
        // Above the menubar popover, which can still be on screen when the
        // window opens.
        window.level = .floating
        packageDetailWindow = window

        // Size explicitly before centring. A freshly created hosting window is
        // still 1x0 at this point, and `center()` on that put an empty rect in
        // the middle so the real content grew out of the corner — measured at
        // frame=(1279, 1082, 1, 0) in a real run.
        window.setContentSize(PackageDetailView.windowSize)
        // Centrar después de la pasada de layout: la content view crece bajo el
        // titlebar y centrar antes deja la ventana 16 pt alta.
        controller.view.layoutSubtreeIfNeeded()
        centerWindow(window)
        // LSUIElement: the process is never frontmost on its own, so without
        // this the window opens unfocused or behind whatever app is in front.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // The popover would auto-close on focus loss anyway; doing it here
        // keeps the transition clean. In-flight brew Tasks live in AppState and
        // are unaffected.
        closePopover()
    }

    private func closePackageDetailWindow() {
        guard let window = packageDetailWindow else { return }
        // Clear first: `close()` fires windowWillClose synchronously, and the
        // delegate callback would otherwise re-enter this method.
        packageDetailWindow = nil
        window.delegate = nil
        window.close()
        appState.releaseDetailWindowProgress()
    }

    /// QA / screenshot affordance: `BrewTUI-Bar --show-manager[=<section>]` or
    /// `--show-popover` opens that surface right after launch.
    ///
    /// A menu bar agent has no other way to be driven from a script — there is
    /// no window to target and clicking a status item needs accessibility
    /// permissions — so verifying the real UI (not an offscreen render) meant
    /// either this or nothing. Ignored entirely when the arguments are absent.
    private func openLaunchArgumentSurface() {
        let arguments = ProcessInfo.processInfo.arguments.dropFirst()
        for argument in arguments {
            if argument == "--show-popover" {
                showPopover()
                return
            }
            guard argument == "--show-manager" || argument.hasPrefix("--show-manager=") else { continue }
            let rawSection = argument.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
            let section = ManagerState.Section(rawValue: rawSection) ?? .services
            showManagerWindow(section: section)
            return
        }
    }

    // MARK: - Notification actions

    /// Registers the notification categories and takes delivery of taps.
    /// Both halves are needed: the categories draw the buttons, the delegate
    /// is what makes them do anything.
    private func setupNotificationActions() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        NotificationAction.registerCategories(on: center)
    }

    @MainActor
    private func handleNotificationAction(_ identifier: String) {
        switch identifier {
        case NotificationAction.upgradeAll:
            Task { await appState.upgradeAll() }
        case NotificationAction.open, UNNotificationDefaultActionIdentifier:
            showPopover()
        default:
            break
        }
    }

    /// `Notification`-free entry point used by the notification actions and the
    /// status item menu: shows the popover if it is not already up.
    private func showPopover() {
        guard let button = statusItem?.button, popover != nil, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        presentPopover(from: button)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // `UNNotificationResponse` is not Sendable — read the identifier here
        // and hop with a plain String instead of the whole response.
        let identifier = response.actionIdentifier
        Task { @MainActor [weak self] in
            self?.handleNotificationAction(identifier)
        }
        completionHandler()
    }

    /// LSUIElement agents are rarely frontmost, but when they are (right after
    /// a Terminal handoff, say) macOS would otherwise swallow the banner.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    // MARK: - Manager window

    /// Opens (or re-focuses) the manager window on `section`.
    ///
    /// Unlike the package detail window this one is *reused*: it is a real
    /// utility window the user resizes and keeps around, and its state holds
    /// data that costs seconds to rebuild.
    private func showManagerWindow(section: ManagerState.Section) {
        let state = managerState ?? ManagerState(appState: appState)
        managerState = state
        state.selection = section

        if let window = managerWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            closePopover()
            return
        }

        let controller = NSHostingController(
            rootView: LocalizedContent { [appState, weak self] in
                ManagerWindowView(
                    appState: appState,
                    manager: state,
                    onClose: { [weak self] in self?.closeManagerWindow() }
                )
            }
        )
        let window = NSWindow(contentViewController: controller)
        window.appearance = appearancePreferences.mode.appearance
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.title = String(localized: "BrewTUI-Bar")
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(ManagerWindowView.windowSize)
        window.contentMinSize = ManagerWindowView.minimumSize
        controller.view.layoutSubtreeIfNeeded()
        centerWindow(window)
        managerWindow = window

        // LSUIElement: without an explicit activate the window opens behind
        // whatever app is frontmost, exactly like the detail window.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        closePopover()
    }

    private func closeManagerWindow() {
        guard let window = managerWindow else { return }
        managerWindow = nil
        window.delegate = nil
        window.close()
    }

    /// True centre of the active screen's visible frame — not `NSWindow.center()`,
    /// which deliberately biases towards the upper third (measured: it placed a
    /// 300pt window at y=857 of a 1440pt screen, entirely above the midpoint).
    /// The window was asked for "in the centre of the Mac".
    private func centerWindow(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: visible.minX + (visible.width - size.width) / 2,
            y: visible.minY + (visible.height - size.height) / 2
        ))
    }

    // MARK: - NSWindowDelegate

    /// Covers the paths that bypass `closePackageDetailWindow()` — the title
    /// bar's close button and Cmd+W.
    /// Stays `@MainActor` (inherited from the class) rather than following
    /// `popoverDidClose`'s `nonisolated` + `Task` shape: `Notification` is not
    /// `Sendable`, so hopping actors here would mean sending it across an
    /// isolation boundary — a hard error under `SWIFT_STRICT_CONCURRENCY=complete`.
    /// `NSWindowDelegate` is `@MainActor` in the SDK, so this satisfies it.
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === packageDetailWindow {
            packageDetailWindow = nil
            appState.releaseDetailWindowProgress()
        } else if window === managerWindow {
            // The state survives: reopening should not re-read every snapshot.
            managerWindow = nil
        }
    }

    // MARK: - NSPopoverDelegate

    /// Called by AppKit when the popover closes for any reason, including
    /// the `.transient` auto-close that bypasses our `closePopover()`.
    /// Without this, the global click-outside monitor stays installed
    /// after a transient close and fires phantom `closePopover()` calls
    /// on the next click in another app — harmless but messy. Cleanup
    /// here makes installClickOutsideMonitor's `guard == nil` accurate.
    nonisolated func popoverDidClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.removeClickOutsideMonitor()
            self?.appState.popoverVisible = false
        }
    }

    private func installClickOutsideMonitor() {
        guard clickOutsideMonitor == nil else { return }
        // Global monitor sólo dispara en clicks fuera de la app, justo lo que
        // queremos. Clicks dentro del popover llegan como eventos locales y no
        // entran por aquí — el popover sigue navegable.
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closePopover()
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }
}
