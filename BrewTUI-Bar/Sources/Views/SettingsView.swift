import SwiftUI
import ServiceManagement
import AppKit

struct SettingsView: View {
    private static let isRunningForPreviews = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"

    // Cross-platform funnel: same URL the popover footer uses for `Renew Pro`.
    private static let manageSubscriptionURL = URL(string: "https://buy.polar.sh/polar_cl_yQsiUeDelyyEQznbWffD1j77JAyP24ra7iEVQ22PA4h")!

    let scheduler: SchedulerService
    let appState: AppState
    let badgePreferences: BadgePreferences
    let appearancePreferences: AppearancePreferences
    private let onClose: (() -> Void)?

    @State private var launchAtLogin: Bool
    @State private var loginError: String?
    @State private var revalidationError: String?
    @AppStorage("confirmUpgradeAll") private var confirmUpgradeAll = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.legibilityWeight) private var legibilityWeight
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    init(
        scheduler: SchedulerService,
        appState: AppState,
        badgePreferences: BadgePreferences,
        launchAtLogin: Bool? = nil,
        appearancePreferences: AppearancePreferences = .shared,
        onClose: (() -> Void)? = nil
    ) {
        self.scheduler = scheduler
        self.appState = appState
        self.badgePreferences = badgePreferences
        self.appearancePreferences = appearancePreferences
        self.onClose = onClose
        let resolvedLaunchAtLogin = launchAtLogin ?? (Self.isRunningForPreviews ? false : SMAppService.mainApp.status == .enabled)
        _launchAtLogin = State(initialValue: resolvedLaunchAtLogin)
    }

    var body: some View {
        VStack(spacing: 12) {
            Text("BrewTUI-Bar Settings")
                .font(.headline)
                .fontWeight(legibilityWeight == .bold ? .bold : .semibold)
                .accessibilityAddTraits(.isHeader)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    generalSection
                    notificationsSection
                    menuBarSection
                    ignoredSection
                    licenseSection
                    advancedSection
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .buttonStyle(.glassPill)
                .toggleStyle(TrailingSettingsToggleStyle())
                .labeledContentStyle(TrailingSettingsLabeledContentStyle())
                .liquidGlassContainer()
            }
            .clipped()

            HStack {
                Spacer()
                Button("Done") {
                    if let onClose { onClose() } else { dismiss() }
                }
                    .buttonStyle(.glassPillProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal)
            .padding(.bottom, 12)
        }
        .padding(.top, 16)
        .background(CrystalAmbientBackground().ignoresSafeArea())
        .presentationBackground(.clear)
        .alert(String(localized: "Login Item Error"), isPresented: Binding(
            get: { loginError != nil },
            set: { if !$0 { loginError = nil } }
        )) {
            Button(String(localized: "OK")) { loginError = nil }
        } message: {
            Text(loginError ?? "")
        }
        .alert(String(localized: "Revalidation Error"), isPresented: Binding(
            get: { revalidationError != nil },
            set: { if !$0 { revalidationError = nil } }
        )) {
            Button(String(localized: "OK")) { revalidationError = nil }
        } message: {
            Text(revalidationError ?? "")
        }
        // DS-002: width fijo para popover, height flexible para que el
        // contenido pueda crecer con Dynamic Type AX1+ sin cortarse. macOS
        // recortara con el tamano maximo del popover cuando sea necesario.
        .frame(width: 360)
        .frame(minHeight: 540)
        .task {
            await scheduler.syncNotificationPermission()
        }
    }

    // MARK: - Login Item

    /// Registra/desregistra el login item y resincroniza el toggle con el
    /// estado real de `SMAppService`. macOS puede dejar el registro en
    /// `.requiresApproval` (sin lanzar): en ese caso abrimos Ajustes del
    /// sistema en vez de dejar el toggle mintiendo.
    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginError = String(
                format: String(localized: "Could not change the login item: %@"),
                error.localizedDescription
            )
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            return
        }

        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLogin = true
        case .requiresApproval:
            // Registrado pero pendiente de que el usuario lo habilite en
            // Ajustes > General > Ítems de inicio.
            launchAtLogin = true
            loginError = String(localized: "BrewTUI-Bar was added to Login Items but needs your approval. Enable it in System Settings › General › Login Items.")
            SMAppService.openSystemSettingsLoginItems()
        default:
            launchAtLogin = false
        }
    }

    // MARK: - Sections

    private var generalSection: some View {
        settingsSection(String(localized: "General")) {
            LabeledContent(String(localized: "Language")) {
                Picker(String(localized: "Language"), selection: Binding(
                    get: { AppLocalization.shared.language },
                    set: { AppLocalization.shared.language = $0 }
                )) {
                    ForEach(AppLanguage.allCases) { language in
                        Text(verbatim: language.label).tag(language)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel(String(localized: "Language"))
                .accessibilityValue(AppLocalization.shared.language.label)
            }

            LabeledContent(String(localized: "Appearance")) {
                Menu {
                    ForEach(AppAppearance.allCases) { mode in
                        Button { appearancePreferences.mode = mode } label: {
                            Label(mode.label, systemImage: appearancePreferences.mode == mode ? "checkmark" : "circle")
                        }
                    }
                } label: {
                    Label(appearancePreferences.mode.label, systemImage: "chevron.down")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .liquidGlassClear(in: Capsule(), interactive: true)
                .accessibilityLabel(String(localized: "Appearance"))
                .accessibilityValue(appearancePreferences.mode.label)
            }

            LabeledContent(String(localized: "Check interval")) {
                Menu {
                    ForEach(SchedulerService.Interval.allCases, id: \.self) { interval in
                        Button { scheduler.interval = interval } label: {
                            Label(interval.label, systemImage: scheduler.interval == interval ? "checkmark" : "circle")
                        }
                    }
                } label: {
                    Label(scheduler.interval.label, systemImage: "chevron.down")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .liquidGlassClear(in: Capsule(), interactive: true)
                .accessibilityLabel(String(localized: "Check interval"))
                .accessibilityValue(scheduler.interval.label)
            }

            Toggle("Launch at login", isOn: $launchAtLogin)
                .accessibilityLabel(String(localized: "Launch at login"))
                .onChange(of: launchAtLogin) { _, newValue in
                    guard !Self.isRunningForPreviews else { return }
                    setLaunchAtLogin(newValue)
                }

            Toggle("Confirm before upgrading all packages", isOn: $confirmUpgradeAll)
                .help(String(localized: "Ask for confirmation before Upgrade All. Off by default."))

            Toggle("Auto-install", isOn: Binding(
                get: { appState.autoInstallEnabled },
                set: { enabled in
                    appState.autoInstallEnabled = enabled
                    if enabled {
                        Task { await appState.refresh() }
                    }
                }
            ))
            .disabled(!appState.canUpgrade)
            .help(String(localized: "Automatically install available updates for your Homebrew packages."))
        }
    }

    private var notificationsSection: some View {
        settingsSection(String(localized: "Notifications")) {
            Toggle("Notifications", isOn: Binding(
                get: { scheduler.notificationsEnabled },
                set: { newValue in
                    scheduler.notificationsEnabled = newValue
                    if newValue {
                        Task { await scheduler.syncNotificationPermission() }
                    }
                }
            ))
            .disabled(scheduler.notificationsDenied)
            .accessibilityLabel(String(localized: "Notifications"))

            if scheduler.notificationsDenied {
                Text("Notifications are disabled in System Settings. Enable them in System Settings > Notifications > BrewTUI-Bar.")
                    .font(.caption)
                    .foregroundStyle(BrewTUIBarTheme.accent(highContrast: colorSchemeContrast == .increased))
            }
        }
    }

    private var menuBarSection: some View {
        settingsSection(String(localized: "Menu Bar Badges")) {
            // Renamed from "Blink icon on updates": the blink is no longer the
            // only presentation. Under Reduce Motion the same preference shows
            // a static count badge instead, so the toggle now controls whether
            // outdated packages are signalled at all.
            Toggle("Show outdated packages", isOn: Binding(
                get: { badgePreferences.showOutdated },
                set: { badgePreferences.showOutdated = $0 }
            ))
            .accessibilityLabel(String(localized: "Show outdated packages"))

            Toggle("Show CVE alerts", isOn: Binding(
                get: { badgePreferences.showCVE },
                set: { badgePreferences.showCVE = $0 }
            ))
            .accessibilityLabel(String(localized: "Show CVE alerts"))

            Toggle("Show sync indicator", isOn: Binding(
                get: { badgePreferences.showSync },
                set: { badgePreferences.showSync = $0 }
            ))
            .accessibilityLabel(String(localized: "Show sync indicator"))

            Text("Toggle the indicators that appear next to BrewTUI-Bar's menu bar icon. Outdated packages blink the icon, or show a count when Reduce Motion is on.")
                .font(.caption)
                .foregroundStyle(CrystalGlass.secondaryText)
        }
    }

    /// The ignore list is invisible by design in the popover (that is the
    /// point), so this is the one place a user can see what they silenced and
    /// undo it package by package.
    @ViewBuilder
    private var ignoredSection: some View {
        let names = appState.ignoredPackages.names.sorted()
        settingsSection(String(localized: "Ignored packages")) {
            if names.isEmpty {
                Text("Packages you skip or always ignore from the update list appear here.")
                    .font(.caption)
                    .foregroundStyle(CrystalGlass.secondaryText)
            } else {
                ForEach(names, id: \.self) { name in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(name)
                                .font(.system(.body, design: .monospaced))
                            Text(appState.ignoredPackages.label(for: name))
                                .font(.caption)
                                .foregroundStyle(CrystalGlass.secondaryText)
                        }
                        Spacer()
                        Button {
                            appState.stopIgnoring(name)
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                        }
                        .buttonStyle(.glassIcon)
                        .help(String(localized: "Show this package again"))
                        .accessibilityLabel(String(format: String(localized: "Stop ignoring %@"), name))
                    }
                }
                Button(role: .destructive) {
                    appState.stopIgnoringAll()
                } label: {
                    Label(String(localized: "Clear the ignore list"), systemImage: "trash")
                }
            }
        }
    }

    private var licenseSection: some View {
        settingsSection(String(localized: "License")) {
            if let summary = appState.licenseSummary {
                LabeledContent(String(localized: "Tier"), value: summary.tierLabel)
                if let email = summary.email, !email.isEmpty {
                    LabeledContent(String(localized: "Email"), value: email)
                }
                if let plan = summary.plan, !plan.isEmpty {
                    LabeledContent(String(localized: "Plan"), value: plan)
                }
                if let validated = summary.lastValidatedAt {
                    LabeledContent(
                        String(localized: "Last validated"),
                        value: validated.formatted(.relative(presentation: .named).locale(AppLocalization.shared.language.locale))
                    )
                }
                if let expires = summary.expiresAt {
                    LabeledContent(
                        String(localized: "Expires"),
                        value: expires.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: AppLocalization.shared.language.locale))
                    )
                }
            } else {
                Text("No license loaded")
                    .font(.caption)
                    .foregroundStyle(CrystalGlass.secondaryText)
            }

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    runRevalidate()
                } label: {
                    Label(String(localized: "Revalidate license"), systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    NSWorkspace.shared.open(Self.manageSubscriptionURL)
                } label: {
                    Label(String(localized: "Manage subscription"), systemImage: "creditcard")
                }
            }
        }
    }

    private var advancedSection: some View {
        settingsSection(String(localized: "Advanced")) {
            // These two sit next to each other and used to read
            // "BrewTUI-Bar version" / "BrewTUI-Bar CLI", which gave the user no
            // way to tell the menu bar app from the command line tool —
            // precisely the screen they land on after a version-mismatch alert.
            LabeledContent(String(localized: "Menu bar app"), value: bundleVersion)
            if let cli = appState.brewTUIBarCliVersion {
                LabeledContent(String(localized: "brewtui-bar CLI"), value: cli)
            }
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    openDataDirectory()
                } label: {
                    Label(String(localized: "Open data folder"), systemImage: "folder")
                }
                Button {
                    openLogs()
                } label: {
                    Label(String(localized: "View logs"), systemImage: "doc.text.magnifyingglass")
                }
            }
        }
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassPanel()
    }

    // MARK: - Actions

    private var bundleVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private func runRevalidate() {
        // Same pattern PopoverView uses for `Open BrewTUI-Bar`: drop a one-shot
        // .command script and hand it to NSWorkspace so the user's default
        // terminal launches `BrewTUI-Bar revalidate`. We don't shell out
        // in-process — BrewTUI-Bar is sandbox-adjacent and we'd lose the user's
        // shell config + interactive prompts.
        do {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("BrewTUI-Bar-revalidate", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let scriptURL = tempDir.appendingPathComponent("BrewTUI-Bar-revalidate.command")
            let script = """
            #!/bin/zsh
            exec brewtui-bar revalidate
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: scriptURL.path
            )
            if !NSWorkspace.shared.open(scriptURL) {
                revalidationError = String(localized: "Could not launch terminal for revalidation.")
            }
        } catch {
            revalidationError = error.localizedDescription
        }
    }

    private func openDataDirectory() {
        let path = NSHomeDirectory() + "/.brewtui-bar"
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()))
        }
    }

    private func openLogs() {
        // Console.app filtered for BrewTUI-Bar's subsystem. NSWorkspace cannot pass
        // a predicate to Console, so we open the app and rely on the user to
        // search for "BrewTUI-Bar". The bundle id is stable.
        let consoleURL = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        NSWorkspace.shared.open(consoleURL)
    }
}

private struct TrailingSettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(configuration)
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
        }
    }
}

private struct TrailingSettingsLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .frame(maxWidth: .infinity, alignment: .leading)
            configuration.content
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Previews

#Preview("Settings / Light and Dark") {
    HStack {
        ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
            SettingsView(
                scheduler: PreviewData.makeScheduler(),
                appState: PreviewData.makeAppState(),
                badgePreferences: BadgePreferences(),
                launchAtLogin: false
            )
            .preferredColorScheme(scheme)
        }
    }
}

#Preview("Spanish") {
    SettingsView(
        scheduler: PreviewData.makeScheduler(),
        appState: PreviewData.makeAppState(),
        badgePreferences: BadgePreferences(),
        launchAtLogin: false
    )
    .environment(\.locale, Locale(identifier: "es"))
}
