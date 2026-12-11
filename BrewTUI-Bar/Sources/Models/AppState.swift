import Foundation
import Observation
import os

private let appStateLogger = Logger(subsystem: "com.molinesdesigns.brewtuibar", category: "AppState")

@MainActor
@Observable
final class AppState {
    var outdatedPackages: [OutdatedPackage] = []
    var services: [BrewService] = []
    var lastChecked: Date?
    var isLoading = false
    var error: String?
    var servicesError: String?
    private var serviceCheckGeneration = 0
    private var dismissedServiceErrors: [String: BrewService] = [:]
    private var dismissedServicesCheckError: String?
    private(set) var installationSnapshot: InventoryService.InstallationSnapshot?

    func isPackageInstalled(_ name: String, kind: PackageKind) -> Bool {
        installationSnapshot?.contains(name, kind: kind) ?? true
    }

    func reconcileInstallations(_ snapshot: InventoryService.InstallationSnapshot) {
        let changed = snapshot != installationSnapshot
        let previousCount = outdatedPackages.count
        installationSnapshot = snapshot
        outdatedPackages.removeAll { !snapshot.contains($0.name, kind: $0.kind) }
        if changed || previousCount != outdatedPackages.count {
            onRefreshComplete?()
        }
    }
    var canUpgrade = true
    var onRefreshComplete: (() -> Void)?

    static let autoInstallBadgeDuration: Duration = .seconds(360)
    var autoInstallEnabled: Bool {
        didSet { defaults.set(autoInstallEnabled, forKey: "autoInstallEnabled") }
    }
    private(set) var isAutoInstalling = false
    private(set) var autoInstallSucceededRecently = false
    private(set) var automaticallyUpdatedPackages: [OutdatedPackage] = []
    private(set) var autoInstallFailures: [String] = []
    private var autoInstallBadgeTask: Task<Void, Never>?
    /// Hook that AppDelegate installs to open the package detail window. Lives
    /// here — next to `onRefreshComplete` — instead of being threaded through
    /// PopoverView → OutdatedListView as a closure parameter: the row that
    /// triggers it is three views deep and already holds `AppState`.
    var onShowPackageDetail: ((OutdatedPackage) -> Void)?
    /// Hook AppDelegate installs to open the manager window. Same shape and
    /// reasoning as `onShowPackageDetail`: the window is owned by AppKit, and
    /// the popover footer is three views away from it.
    var onShowManager: ((ManagerState.Section) -> Void)?
    /// App-local "stop nagging me about this" list. Owned here (not in
    /// AppDelegate like BadgePreferences) because `upgradeAll` and the badge
    /// count both have to honour it — a view-level store would have let the
    /// badge keep counting packages the user had already silenced.
    let ignoredPackages: IgnoredPackages
    /// Result of a one-shot action that is not an upgrade (pin, service
    /// control, cleanup…). Carries an optional Terminal command for the sudo
    /// cases, mirroring `upgradeNeedsTerminal` without overloading it.
    var actionNotice: ActionNotice?
    /// Name of the service whose start/stop/restart is currently running, so
    /// the row can show a spinner and refuse a second click.
    var serviceActionInFlight: String?
    var cveAlerts: [CVEAlert] = []
    var cveCheckError: String?
    var syncActivity = false
    var syncMachineCount = 0
    // Friendly toast shown after BrewTUI-Bar publishes a `last-action.json`,
    // and after an upgrade finishes. The 30s auto-clear only starts once the
    // popover is actually on screen — the popover is closed most of the time,
    // so a timer started on arrival used to expire before anyone saw it.
    var lastActionMessage: String?
    private var lastActionFadeTask: Task<Void, Never>?
    /// Set by AppDelegate as the popover is shown/hidden. Gates the toast's
    /// auto-fade so a message can wait for the user instead of expiring unseen.
    var popoverVisible = false {
        didSet {
            guard popoverVisible != oldValue else { return }
            if popoverVisible {
                scheduleLastActionFade()
            } else {
                lastActionFadeTask?.cancel()
                lastActionFadeTask = nil
            }
        }
    }
    /// Snapshot of the license decoded at launch. Used by PopoverView's footer
    /// (tier badge) and SettingsView's License section. nil until the launch
    /// task in AppDelegate populates it.
    var licenseSummary: LicenseSummary?
    /// Version of the BrewTUI-Bar CLI on PATH. Populated alongside the license at
    /// launch; shown in SettingsView's About section.
    var brewTUIBarCliVersion: String?
    /// New BrewTUI-Bar version detected by `brew outdated`. Surfaced as a
    /// discrete `↑` indicator in the popover footer when non-nil; clicking
    /// opens Terminal with `brew upgrade --cask BrewTUI-Bar`. Kept separate
    /// from `outdatedPackages` so the self-cask never inflates the user-facing
    /// outdated count.
    var selfUpdateVersion: String?
    /// Live state of an in-flight `brew upgrade`. PopoverView shows the
    /// InstallProgressView sheet whenever this is non-nil. A clean run clears
    /// it automatically once the queue drains (see `finishQueueRun`); a run
    /// that failed stays parked so the user can read what happened.
    var installProgress: InstallProgress?
    /// Who is rendering `installProgress` right now. The popover sheet and the
    /// package detail window read the same state, so without an owner both
    /// would present at once — and `finishQueueRun` would clear the progress
    /// out from under the window at the exact moment it needs to show the
    /// result and start its auto-close countdown.
    enum ProgressPresentation: Sendable, Equatable {
        case sheet
        case detailWindow
    }

    private(set) var progressPresentation: ProgressPresentation = .sheet
    /// Reason of the last failed upgrade. Kept apart from `error` on purpose:
    /// `error` drives a full-page state in PopoverView that hides the package
    /// list, which is the wrong shape for "one package out of N failed".
    /// Rendered as a dismissible banner instead.
    var upgradeFailureNotice: String?
    /// The last failure was `sudo` asking for a password we cannot provide from
    /// a menubar process. Drives the "Run in Terminal" affordance on the failure
    /// banner: retrying in-app would fail identically every time.
    var upgradeNeedsTerminal = false
    /// "What's new in Homebrew" modal state. Populated lazily the first time
    /// the user opens the modal (or refreshes it); the modal renders empty
    /// states for loading/error so the user knows what's happening.
    var newPackagesFormulae: [NewPackage] = []
    var newPackagesCasks: [NewPackage] = []
    var newPackagesLoading = false
    var newPackagesError: String?
    var newPackagesFetchedAt: Date?
    /// Catalog search state. The modal's search field queries ALL of Homebrew
    /// (core taps + any third-party taps, via `CatalogSearchService`), not just
    /// the recently-added feed above. An empty/short query clears these so the
    /// modal falls back to showing the novelties feed.
    var catalogSearchResultsFormulae: [NewPackage] = []
    var catalogSearchResultsCasks: [NewPackage] = []
    var catalogSearching = false
    var catalogSearchError: String?
    /// Trimmed query the current results correspond to, so the view can tell
    /// whether `catalogSearchResults*` are for what's typed now.
    var catalogSearchQuery = ""
    /// Diagnostic modal for a failed `brew services` entry. The popover opens
    /// this when the user clicks a service error row.
    var serviceDiagnostics: ServiceDiagnostics?

    /// Cola serial de upgrades. Cada petición (paquete suelto o upgrade-all) se
    /// encola y la procesa un único worker en orden, de modo que las peticiones
    /// recibidas mientras otro upgrade está corriendo se ejecutan después
    /// en vez de descartarse. `installProgress` muestra siempre la
    /// petición en curso; al terminar una, el worker arranca la siguiente
    /// reemplazando el contenido del modal.
    private struct UpgradeRequest {
        let id = UUID()
        let mode: InstallProgress.Mode
        let seeds: [String]
        let arguments: [String]
        /// `false` → `arguments` are the packages of a `brew upgrade` run
        /// (the historical shape). `true` → `arguments` are the full brew
        /// command line (`install --cask foo`), streamed through `streamBrew`.
        var usesRawCommand: Bool = false
    }
    private var upgradeQueue: [UpgradeRequest] = []
    private var upgradeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var upgradeWorker: Task<Void, Never>?

    /// Names of packages already completed in the current queue run, so a
    /// chained batch can report everything it did once the queue drains
    /// instead of each modal overwriting the previous result.
    private var completedInCurrentRun: [String] = []
    /// Seeds of the request the worker is running right now. It has already
    /// been popped off `upgradeQueue`, so dedup checks need this too.
    private var inFlightSeeds: [String]?

    /// Número de upgrades esperando turno detrás del que se muestra ahora.
    /// Lo consume el modal para indicar "N en cola".
    var queuedUpgradeCount: Int { upgradeQueue.count }

    /// Dedupes concurrent calls to `loadNewPackagesIfNeeded`. Non-nil means
    /// a fetch is in flight; new callers piggyback on it.
    private var newPackagesTask: Task<Void, Never>?

    /// Debounce/cancel handle for `searchCatalog`. Each keystroke cancels the
    /// previous in-flight search before scheduling a new one.
    private var catalogSearchTask: Task<Void, Never>?

    /// Serializes `refresh()` so only one `brew update`/outdated/services chain
    /// runs at a time. `pendingCoalescedForce` merges overlapping `force: true`
    /// callers (scheduler + LastActionMonitor) into a single follow-up pass.
    private var refreshTask: Task<Void, Never>?
    private var pendingCoalescedForce = false

    private let checker: any BrewChecking
    private let defaults: UserDefaults
    private let autoInstallBadgeDuration: Duration

    init(
        checker: any BrewChecking = BrewChecker(),
        ignoredPackages: IgnoredPackages = IgnoredPackages(),
        defaults: UserDefaults = .standard,
        autoInstallBadgeDuration: Duration = AppState.autoInstallBadgeDuration
    ) {
        self.checker = checker
        self.ignoredPackages = ignoredPackages
        self.defaults = defaults
        self.autoInstallBadgeDuration = autoInstallBadgeDuration
        self.autoInstallEnabled = defaults.bool(forKey: "autoInstallEnabled")
    }

    /// What the user actually sees: everything brew reported minus the
    /// packages they chose to silence. Every count and list in the UI reads
    /// this, not `outdatedPackages`.
    var visibleOutdatedPackages: [OutdatedPackage] {
        outdatedPackages.filter { !ignoredPackages.isIgnored($0) }
    }

    var ignoredOutdatedPackages: [OutdatedPackage] {
        outdatedPackages.filter { ignoredPackages.isIgnored($0) }
    }

    var outdatedCount: Int { visibleOutdatedPackages.count }
    var ignoredCount: Int { ignoredOutdatedPackages.count }
    var errorServices: [BrewService] {
        services.filter { $0.hasError && dismissedServiceErrors[$0.name] != $0 }
    }
    var visibleServicesCheckError: String? {
        servicesError == dismissedServicesCheckError ? nil : servicesError
    }

    func dismissServiceErrors() {
        for service in errorServices {
            dismissedServiceErrors[service.name] = service
        }
        dismissedServicesCheckError = servicesError
    }
    /// Services sorted for the manager window: errors first, then running,
    /// then everything else alphabetically.
    var sortedServices: [BrewService] {
        services.sorted { lhs, rhs in
            func rank(_ service: BrewService) -> Int {
                if service.hasError { return 0 }
                if service.isRunning { return 1 }
                return 2
            }
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
    var criticalCveCount: Int { cveAlerts.filter { $0.severity == .critical || $0.severity == .high }.count }

    var lastSchedulerError: (message: String, date: String)? {
        guard let dict = UserDefaults.standard.dictionary(forKey: "lastSchedulerError"),
              let message = dict["message"] as? String,
              let date = dict["date"] as? String
        else { return nil }
        return (message, date)
    }

    func refresh(force: Bool = false) async {
        // The automatic batch refreshes once after its last brew command.
        guard !isAutoInstalling else { return }
        guard force || !isLoading else { return }

        if let running = refreshTask {
            if force {
                pendingCoalescedForce = true
            } else {
                return
            }
            await running.value
            if pendingCoalescedForce {
                pendingCoalescedForce = false
                await refresh(force: true)
            }
            return
        }

        refreshTask = Task {
            defer { refreshTask = nil }
            await performRefresh()
            while pendingCoalescedForce {
                pendingCoalescedForce = false
                await performRefresh()
            }
            if error == nil, autoInstallEnabled, canUpgrade, upgradeWorker == nil {
                let packages = visibleOutdatedPackages.filter { !$0.pinned }
                if !packages.isEmpty {
                    startUpgradeWorkerIfNeeded(automaticallyUpgrading: packages)
                }
            }
        }
        await refreshTask?.value
    }

    private func performRefresh() async {
        isLoading = true
        error = nil
        defer {
            isLoading = false
            onRefreshComplete?()
        }

        // Refresh the tap index before `brew outdated`. Running both in parallel
        // (PERF-011) caused false "up to date" results because outdated reads the
        // local formula index, which is stale until `brew update` finishes.
        await checker.updateIndex()

        async let outdatedResult = checker.checkOutdated()
        async let servicesRefresh: Void = refreshServices()

        do {
            let result = try await outdatedResult
            outdatedPackages = result.formulae + result.casks
            selfUpdateVersion = result.selfUpdateVersion
            lastChecked = Date()
        } catch {
            appStateLogger.error("Outdated check failed: \(error.localizedDescription, privacy: .public) | \(String(describing: error), privacy: .public)")
            self.error = error.localizedDescription
        }

        await servicesRefresh
    }

    func updateCVEAlerts(_ alerts: [CVEAlert]) {
        cveAlerts = alerts.sorted { $0.severity.sortOrder < $1.severity.sortOrder }
    }

    func updateSyncStatus(hasActivity: Bool, machineCount: Int) {
        syncActivity = hasActivity
        syncMachineCount = machineCount
    }

    // Builds a localized banner from the cross-process action payload and
    // schedules an auto-fade. Refreshes `outdatedPackages` so the badge lines
    // up with what the message claims is left.
    func applyLastAction(_ action: LastAction) {
        let message = formatLastActionMessage(
            action: action.action,
            packages: action.packages,
            remaining: action.remainingOutdated
        )
        postNotice(message)
        Task { await self.refresh(force: true) }
    }

    /// Publishes a toast into the popover banner. The fade countdown only runs
    /// while the popover is visible, so a notice raised with the popover closed
    /// survives until the user actually opens it.
    func postNotice(_ message: String) {
        lastActionMessage = message
        lastActionFadeTask?.cancel()
        lastActionFadeTask = nil
        if popoverVisible {
            scheduleLastActionFade()
        }
    }

    private func scheduleLastActionFade() {
        guard lastActionMessage != nil, lastActionFadeTask == nil else { return }
        lastActionFadeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.lastActionMessage = nil
            self.lastActionFadeTask = nil
        }
    }

    func dismissLastActionMessage() {
        lastActionFadeTask?.cancel()
        lastActionFadeTask = nil
        lastActionMessage = nil
    }

    func dismissUpgradeFailureNotice() {
        upgradeFailureNotice = nil
        upgradeNeedsTerminal = false
    }

    func showServiceDiagnostics(for service: BrewService) async {
        let requestID = UUID()
        let serviceName = service.name
        let diagnostics = ServiceDiagnostics(id: requestID, serviceName: serviceName)
        serviceDiagnostics = diagnostics

        do {
            let output = try await checker.serviceDiagnostics(for: serviceName)
            guard serviceDiagnostics?.id == requestID else { return }
            diagnostics.output = output
            diagnostics.isLoading = false
        } catch {
            guard serviceDiagnostics?.id == requestID else { return }
            diagnostics.output = error.localizedDescription
            diagnostics.isLoading = false
        }
    }

    func dismissServiceDiagnostics() {
        serviceDiagnostics = nil
    }

    // MARK: - Action notices

    func postActionNotice(_ message: String) {
        actionNotice = ActionNotice(message: message)
    }

    func presentActionFailure(_ error: Error) {
        appStateLogger.error("Action failed: \(error.localizedDescription, privacy: .public)")
        actionNotice = ActionNotice.failure(error)
    }

    func dismissActionNotice() {
        actionNotice = nil
    }

    // MARK: - Pin / ignore

    /// `brew pin` / `brew unpin`. Formula-only — Homebrew has no cask pin, so
    /// the row offers the local ignore list for casks instead of failing.
    func setPin(_ pinned: Bool, package: OutdatedPackage) async {
        guard package.kind == .formula else {
            actionNotice = ActionNotice(
                message: String(localized: "Homebrew can only pin formulae. Use “Ignore” for casks."),
                isError: true
            )
            return
        }
        do {
            try await checker.setPin(pinned, package: package.name)
            postActionNotice(
                pinned
                    ? String(format: String(localized: "Pinned %@."), package.name)
                    : String(format: String(localized: "Unpinned %@."), package.name)
            )
            await refresh(force: true)
        } catch {
            presentActionFailure(error)
        }
    }

    /// Hides this exact version. A newer one brings the package back on its own.
    func skipVersion(_ package: OutdatedPackage) {
        ignoredPackages.skipVersion(package)
        postActionNotice(
            String(format: String(localized: "Skipping %1$@ %2$@."), package.name, package.currentVersion)
        )
        // The badge is driven by `outdatedCount`, which now excludes this
        // package — repaint it without waiting for the next scheduled refresh.
        onRefreshComplete?()
    }

    func ignoreAlways(_ package: OutdatedPackage) {
        ignoredPackages.ignoreAlways(package.name)
        postActionNotice(String(format: String(localized: "Ignoring %@ from now on."), package.name))
        onRefreshComplete?()
    }

    func stopIgnoring(_ name: String) {
        ignoredPackages.clear(name)
        postActionNotice(String(format: String(localized: "%@ is back in the list."), name))
        onRefreshComplete?()
    }

    func stopIgnoringAll() {
        ignoredPackages.clearAll()
        postActionNotice(String(localized: "Ignore list cleared."))
        onRefreshComplete?()
    }

    // MARK: - Service control

    /// Re-reads `brew services list` only. The full `refresh()` runs
    /// `brew update` first, which takes tens of seconds — far too slow as
    /// feedback for a button the user just pressed.
    func refreshServices() async {
        serviceCheckGeneration += 1
        let generation = serviceCheckGeneration
        do {
            let result = try await checker.checkServices()
            guard generation == serviceCheckGeneration else { return }
            dismissedServiceErrors = dismissedServiceErrors.filter { _, dismissed in
                result.contains(dismissed)
            }
            services = result
            servicesError = nil
            dismissedServicesCheckError = nil
        } catch {
            guard generation == serviceCheckGeneration else { return }
            appStateLogger.error("Services refresh failed: \(error.localizedDescription, privacy: .public)")
            if servicesError != error.localizedDescription { dismissedServicesCheckError = nil }
            servicesError = error.localizedDescription
        }
    }

    /// Returns the notice it published so callers that need the outcome — the
    /// `ControlServiceIntent`, which has to answer Shortcuts — read *this*
    /// run's result instead of whatever `actionNotice` happens to hold (a
    /// notice from an earlier action survives until the user dismisses it).
    @discardableResult
    func controlService(_ action: BrewServiceAction, service: BrewService) async -> ActionNotice {
        guard serviceActionInFlight == nil else {
            return ActionNotice(
                message: String(localized: "Another service action is still running."),
                isError: true
            )
        }
        serviceActionInFlight = service.name
        defer { serviceActionInFlight = nil }

        let notice: ActionNotice
        do {
            try await checker.controlService(action, name: service.name)
            let template: String = switch action {
            case .start:   String(localized: "Started %@.")
            case .stop:    String(localized: "Stopped %@.")
            case .restart: String(localized: "Restarted %@.")
            }
            notice = ActionNotice(message: String(format: template, service.name))
            actionNotice = notice
        } catch {
            appStateLogger.error("Service action failed: \(error.localizedDescription, privacy: .public)")
            notice = ActionNotice.failure(error)
            actionNotice = notice
        }
        await refreshServices()
        return notice
    }

    // MARK: - Install / uninstall

    /// `brew install`. Routed through the same queue and progress modal as
    /// upgrades: rows are seeded up front because `brew install` never prints
    /// the `==> Upgrading` line the stream parser uses to discover packages.
    func install(package name: String, kind: PackageKind) async {
        guard canUpgrade else {
            actionNotice = ActionNotice(message: String(localized: "Pro license expired"), isError: true)
            return
        }
        let flag = kind == .cask ? "--cask" : "--formula"
        await enqueueUpgrade(UpgradeRequest(
            mode: .install(name),
            seeds: [name],
            arguments: ["install", flag, name],
            usesRawCommand: true
        ))
    }

    func uninstall(package name: String, kind: PackageKind, completely: Bool = false) async {
        guard canUpgrade else {
            actionNotice = ActionNotice(message: String(localized: "Pro license expired"), isError: true)
            return
        }
        let flag = kind == .cask ? "--cask" : "--formula"
        var arguments = ["uninstall", flag]
        if completely {
            arguments.append(kind == .cask ? "--zap" : "--force")
        }
        arguments.append(name)
        await enqueueUpgrade(UpgradeRequest(
            mode: .uninstall(name),
            seeds: [name],
            arguments: arguments,
            usesRawCommand: true
        ))
    }

    private func formatLastActionMessage(action: String, packages: [String], remaining: Int) -> String {
        let isUpgrade = action == "upgrade"
        let pkgLabel: String
        if packages.isEmpty {
            pkgLabel = String(localized: "some packages")
        } else if packages.count == 1, let only = packages.first {
            pkgLabel = only
        } else {
            let template = String(localized: "%lld packages")
            pkgLabel = String(format: template, Int64(packages.count))
        }

        let actionLine: String
        if isUpgrade {
            let template = String(localized: "Just upgraded %@ from BrewTUI-Bar.")
            actionLine = String(format: template, pkgLabel)
        } else {
            // install / uninstall — keep the wording neutral so future actions
            // surface here without code changes per verb.
            let template = String(localized: "BrewTUI-Bar just ran %@ on %@.")
            actionLine = String(format: template, action, pkgLabel)
        }

        let tailLine: String
        if remaining == 0 {
            tailLine = String(localized: "No packages left to update — you're all set.")
        } else if remaining == 1 {
            tailLine = String(localized: "1 package still pending an update.")
        } else {
            let template = String(localized: "%lld packages still pending an update.")
            tailLine = String(format: template, Int64(remaining))
        }

        return "\(actionLine) \(tailLine)"
    }

    func upgrade(package name: String, kind requestedKind: PackageKind? = nil) async {
        guard canUpgrade else {
            error = String(localized: "Pro license expired")
            return
        }
        // Repeated clicks or another entry point must not enqueue the same
        // package twice. The check
        // has to cover the running request as well as the queued ones: the
        // worker pops with `removeFirst()`, so the package being upgraded right
        // now is no longer in `upgradeQueue`.
        let alreadyQueued = upgradeQueue.contains { $0.seeds == [name] }
        let alreadyRunning = inFlightSeeds == [name]
        guard !alreadyQueued, !alreadyRunning else { return }
        // Look up the package's kind so we can pass `--cask`/`--formula`
        // explicitly. Without it `brew upgrade <name>` is ambiguous for
        // certain casks and can silently no-op (exit 0, "Warning: Not
        // upgrading X, the latest version is already installed"), leaving
        // the modal showing "Done" over a package that's still outdated.
        let kind = requestedKind ?? outdatedPackages.first(where: { $0.name == name })?.kind ?? .formula
        let typeFlag = kind == .cask ? "--cask" : "--formula"
        await enqueueUpgrade(
            UpgradeRequest(mode: .singlePackage(name), seeds: [name], arguments: [typeFlag, name])
        )
    }

    func upgradeAll() async {
        guard canUpgrade else {
            error = String(localized: "Pro license expired")
            return
        }
        // Seed the progress with what we currently know is outdated so the
        // modal can render its rows immediately. The stream then refines the
        // list as `==> Upgrading X` lines arrive (brew may skip pinned or
        // already-current packages between our last refresh and now).
        // Pinned *and* locally ignored packages are excluded. Missing the
        // second filter would make "Upgrade All" resurrect every package the
        // user had just silenced, which is the whole point of the feature.
        let seeds = visibleOutdatedPackages
            .filter { !$0.pinned }
            .map(\.name)
        // No seeds means one of two very different things. If we know of no
        // outdated package at all, a plain `brew upgrade` is still the right
        // call — our snapshot may simply be stale. If we know of several and
        // every one is pinned or ignored, running it would upgrade exactly
        // what the user asked us to leave alone.
        if seeds.isEmpty, !outdatedPackages.isEmpty {
            postNotice(String(localized: "Nothing to upgrade — every pending package is pinned or ignored."))
            return
        }
        // `brew upgrade` with no arguments upgrades *everything*, ignore list
        // included — filtering the seeds would only have fixed the modal's row
        // list while brew went ahead and upgraded the package anyway. So the
        // names go on the command line as soon as anything is being silenced,
        // and only then: passing them always would lose brew's own ordering
        // and its handling of packages that appeared since the last refresh.
        let arguments = ignoredOutdatedPackages.isEmpty ? [] : seeds
        await enqueueUpgrade(UpgradeRequest(mode: .all, seeds: seeds, arguments: arguments))
    }

    /// Encola una petición de upgrade y suspende hasta que ESA petición concreta
    /// termina, preservando el contrato `await state.upgrade(...)` que usan la
    /// UI y los tests. Si el worker ya está procesando otra petición, esta
    /// espera su turno en la cola en vez de descartarse (antes, un segundo
    /// upgrade simultáneo se perdía por el `guard !isLoading`).
    private func enqueueUpgrade(_ request: UpgradeRequest) async {
        upgradeQueue.append(request)
        startUpgradeWorkerIfNeeded()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            // Sin carrera: estamos en el @MainActor y no cedemos entre el
            // append y este registro, así que el worker (que sólo avanza al
            // suspendernos aquí) nunca resume antes de que el waiter exista.
            upgradeWaiters[request.id] = continuation
        }
    }

    /// Arranca el worker serial si no hay uno vivo. Drena la cola en orden:
    /// cada petición corre su `runUpgradeStream` completo (incluido el refresh
    /// final) antes de sacar la siguiente, así que los modales se encadenan sin
    /// solaparse.
    private func startUpgradeWorkerIfNeeded(automaticallyUpgrading packages: [OutdatedPackage] = []) {
        guard upgradeWorker == nil else { return }
        completedInCurrentRun = []
        // Cleared per queue run, not per request: chained requests each used to
        // wipe the previous one's failure, so a sudo-blocked cask upgraded as
        // part of "Upgrade All" lost both its banner and the Terminal button
        // the moment the next queued request started.
        upgradeFailureNotice = nil
        upgradeNeedsTerminal = false
        upgradeWorker = Task { @MainActor in
            defer { upgradeWorker = nil }
            if !packages.isEmpty {
                await runAutoInstall(packages)
            }
            while !upgradeQueue.isEmpty {
                let request = upgradeQueue.removeFirst()
                inFlightSeeds = request.seeds
                await runUpgradeStream(
                    mode: request.mode,
                    seeds: request.seeds,
                    arguments: request.arguments,
                    usesRawCommand: request.usesRawCommand
                )
                inFlightSeeds = nil
                upgradeWaiters.removeValue(forKey: request.id)?.resume()
            }
            // Queue drained. Chaining replaces the modal's contents in place,
            // so without this the result of every run but the last would be
            // lost unless the user happened to be watching. Summarise the
            // whole batch in the banner, which now waits for the popover.
            finishQueueRun()
        }
    }

    private func runAutoInstall(_ packages: [OutdatedPackage]) async {
        guard autoInstallEnabled, canUpgrade else { return }
        let candidates = packages.filter { isPackageInstalled($0.name, kind: $0.kind) }
        guard !candidates.isEmpty else { return }
        automaticallyUpdatedPackages = []
        autoInstallFailures = []
        isAutoInstalling = true
        onRefreshComplete?()

        for package in candidates {
            guard autoInstallEnabled, canUpgrade, !Task.isCancelled else { break }
            guard !ignoredPackages.isIgnored(package),
                  isPackageInstalled(package.name, kind: package.kind) else { continue }
            let flag = package.kind == .cask ? "--cask" : "--formula"
            var succeeded = false
            var failure: String?
            for await event in checker.streamUpgrade(packages: [flag, package.name]) {
                switch event {
                case .success:
                    succeeded = true
                case .failure(let reason), .packageStage(_, .failed(let reason)):
                    failure = reason
                default:
                    break
                }
            }
            if succeeded, failure == nil {
                automaticallyUpdatedPackages.append(package)
            } else {
                let reason = failure ?? String(localized: "Homebrew did not perform any upgrade")
                autoInstallFailures.append("\(package.name): \(reason)")
            }
        }

        if autoInstallFailures.isEmpty, !automaticallyUpdatedPackages.isEmpty {
            autoInstallBadgeTask?.cancel()
            autoInstallSucceededRecently = true
            autoInstallBadgeTask = Task { [weak self, autoInstallBadgeDuration] in
                try? await Task.sleep(for: autoInstallBadgeDuration, clock: .continuous)
                guard !Task.isCancelled, let self else { return }
                self.autoInstallSucceededRecently = false
                self.onRefreshComplete?()
            }
        }
        isAutoInstalling = false
        onRefreshComplete?()

        await refresh(force: true)
    }

    /// Closes out a drained queue: reports what got upgraded in the banner and,
    /// on a clean run, dismisses the modal instead of leaving it parked until
    /// the user clicks Done. A modal with a failure stays put — that one the
    /// user needs to read.
    private func finishQueueRun() {
        let completed = completedInCurrentRun
        completedInCurrentRun = []

        let hasFailure = installProgress?.finalError != nil
        if !hasFailure, !completed.isEmpty {
            postNotice(upgradeSummaryMessage(for: completed))
        }

        guard !hasFailure, installProgress?.isFinished == true else { return }
        // La ventana de detalle cierra sola tras su cuenta atrás y necesita el
        // progreso terminado para pintar el resultado mientras tanto. Limpiarlo
        // aquí la dejaría en blanco justo en el instante del éxito.
        guard progressPresentation == .sheet else { return }
        installProgress = nil
    }

    private func upgradeSummaryMessage(for packages: [String]) -> String {
        if packages.count == 1, let only = packages.first {
            return String(format: String(localized: "Upgraded %@."), only)
        }
        return String(format: String(localized: "Upgraded %lld packages."), Int64(packages.count))
    }

    /// Dismisses the install-progress sheet. Allowed only once the run has
    /// finished — the view binding gates the close button on `isFinished`.
    func dismissInstallProgress() {
        guard installProgress?.isFinished == true else { return }
        installProgress = nil
        progressPresentation = .sheet
    }

    /// Aborts the in-flight install and discards everything still queued.
    /// Cancelling the worker propagates to the `for await` loop in
    /// `runUpgradeStream`, the stream's `onTermination` fires and brew receives
    /// SIGTERM. Queued requests are dropped and their waiters resumed so no
    /// `await enqueueUpgrade` stays suspended. The modal keeps a `.failed`
    /// final state so the user can read the outcome before dismissing.
    func cancelInstallProgress() {
        guard installProgress?.isFinished == false else { return }
        let pending = upgradeQueue
        upgradeQueue.removeAll()
        for request in pending {
            upgradeWaiters.removeValue(forKey: request.id)?.resume()
        }
        upgradeWorker?.cancel()
        installProgress?.finishFailure(String(localized: "Cancelled"))
        // The worker re-enters after the cancelled stream returns, resumes the
        // current request's waiter and exits (queue is now empty).
    }

    // MARK: - Package detail window

    /// Asks AppDelegate to open the detail window for `package`. No-op when no
    /// hook is installed (previews, tests).
    func showPackageDetail(_ package: OutdatedPackage) {
        onShowPackageDetail?(package)
    }

    /// Opens the manager window on `section`. No-op without a hook (previews).
    func showManager(_ section: ManagerState.Section = .services) {
        onShowManager?(section)
    }

    /// Upgrade launched from the detail window. Claims ownership of
    /// `installProgress` *before* enqueuing so neither the popover sheet nor
    /// `finishQueueRun` touches it, and hands ownership straight back if the
    /// request never made it into the queue (no Pro license, or the package was
    /// already queued/in flight from somewhere else).
    func upgradeFromDetailWindow(package name: String, kind: PackageKind? = nil) async {
        progressPresentation = .detailWindow
        await upgrade(package: name, kind: kind)
        if installProgress == nil {
            progressPresentation = .sheet
        }
    }

    /// Called when the detail window goes away. Hands a still-running upgrade
    /// back to the popover sheet so it keeps a surface, and drops a finished
    /// one the user has already seen.
    func releaseDetailWindowProgress() {
        guard progressPresentation == .detailWindow else { return }
        progressPresentation = .sheet
        if installProgress?.isFinished == true {
            installProgress = nil
        }
    }

    // MARK: - What's new in Homebrew

    /// Triggers a NewPackagesService fetch, reusing the in-flight task if any.
    /// `force: true` bypasses the 24h cache (the modal's refresh button passes
    /// this). Errors are surfaced via `newPackagesError`; partial data still
    /// shows so a flaky GitHub doesn't blank the modal.
    func loadNewPackagesIfNeeded(force: Bool = false) {
        if newPackagesTask != nil { return }
        newPackagesLoading = true
        newPackagesError = nil
        newPackagesTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.newPackagesLoading = false
                self.newPackagesTask = nil
            }
            do {
                let result = try await NewPackagesService.shared.fetchNewPackages(force: force)
                self.newPackagesFormulae = result.formulae
                self.newPackagesCasks = result.casks
                self.newPackagesFetchedAt = result.fetchedAt
            } catch {
                appStateLogger.warning("New packages fetch failed: \(error.localizedDescription, privacy: .public)")
                self.newPackagesError = error.localizedDescription
            }
        }
    }

    /// Searches the entire Homebrew catalog for `rawQuery`, debounced ~250 ms so
    /// fast typing spawns `brew` once, not per keystroke. A query shorter than
    /// `CatalogSearchService.minQueryLength` clears the results, dropping the
    /// modal back to the novelties feed. Hits that are also current novelties
    /// get their `addedAt` backfilled so the row keeps its "added X ago" pill.
    func searchCatalog(_ rawQuery: String) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        catalogSearchTask?.cancel()

        guard query.count >= CatalogSearchService.minQueryLength else {
            catalogSearchTask = nil
            catalogSearching = false
            catalogSearchError = nil
            catalogSearchQuery = ""
            catalogSearchResultsFormulae = []
            catalogSearchResultsCasks = []
            return
        }

        catalogSearching = true
        catalogSearchError = nil
        catalogSearchTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))   // debounce
            } catch {
                return // cancelled by a newer keystroke before the network hit
            }
            do {
                let results = try await CatalogSearchService.shared.search(query)
                if Task.isCancelled { return }
                self.catalogSearchResultsFormulae = self.backfillNovelty(results.formulae, kind: .formula)
                self.catalogSearchResultsCasks = self.backfillNovelty(results.casks, kind: .cask)
                self.catalogSearchQuery = query
                self.catalogSearchError = nil
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                appStateLogger.warning("Catalog search failed: \(error.localizedDescription, privacy: .public)")
                self.catalogSearchError = error.localizedDescription
                self.catalogSearchResultsFormulae = []
                self.catalogSearchResultsCasks = []
                self.catalogSearchQuery = query
            }
            self.catalogSearching = false
            self.catalogSearchTask = nil
        }
    }

    /// Copies the `addedAt` date from the recently-added feed onto matching
    /// search hits, so a result that is also a current novelty keeps its date
    /// pill while plain catalog hits stay dateless.
    private func backfillNovelty(_ hits: [NewPackage], kind: NewPackage.Kind) -> [NewPackage] {
        let feed = kind == .formula ? newPackagesFormulae : newPackagesCasks
        guard !feed.isEmpty else { return hits }
        let dateByName: [String: Date] = Dictionary(
            feed.compactMap { pkg in pkg.addedAt.map { (pkg.name, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        return hits.map { hit in
            guard let date = dateByName[hit.name] else { return hit }
            return NewPackage(name: hit.name, kind: hit.kind, addedAt: date, desc: hit.desc, homepage: hit.homepage)
        }
    }

    // MARK: - Streaming upgrade core

    /// Shared driver for single-package and upgrade-all flows. Consumes
    /// `BrewUpgradeStream` events, mutates `installProgress`, then refreshes
    /// the outdated list when the stream finishes.
    private func runUpgradeStream(
        mode: InstallProgress.Mode,
        seeds: [String],
        arguments: [String],
        usesRawCommand: Bool = false
    ) async {
        switch mode {
        case .singlePackage(let name), .uninstall(let name):
            let kind: PackageKind = arguments.contains("--cask") ? .cask : .formula
            guard isPackageInstalled(name, kind: kind) else {
                actionNotice = ActionNotice(message: String(format: String(localized: "%@ is no longer installed."), name))
                return
            }
        case .all, .install:
            break
        }
        isLoading = true
        error = nil
        installProgress = InstallProgress(mode: mode, seeds: seeds)

        // Drive the stream on the main actor — AppState is @MainActor, every
        // mutation happens here, and the modal observes the same actor. The
        // checker injects a real `BrewUpgradeStream` in production, while the
        // test MockChecker inherits the protocol's fallback (which routes
        // through `upgradePackage`/`upgradeAll`).
        var succeeded = true
        // Composed after the loop, never inside it: mid-stream we do not yet
        // know how many packages made it through, and the banner has to say
        // "3 upgraded, 1 failed" rather than a flat "upgrade failed" when brew
        // kept going past a broken cask (which `cask/upgrade.rb` does).
        var failureReason: String?
        var actionNeedsTerminal = false
        let events = usesRawCommand
            ? checker.streamBrew(arguments: arguments)
            : checker.streamUpgrade(packages: arguments)
        for await event in events {
            switch event {
            case .packageDiscovered(let name):
                installProgress?.mark(name, stage: .pending)
            case .packageStage(let name, let stage):
                installProgress?.mark(name, stage: stage)
            case .logLine:
                break
            case .adminPasswordRequired:
                if usesRawCommand {
                    actionNeedsTerminal = true
                } else {
                    upgradeNeedsTerminal = true
                }
            case .success:
                installProgress?.finishSuccess()
            case .failure(let reason):
                succeeded = false
                failureReason = reason
                installProgress?.finishFailure(reason)
            }
        }

        // Defense in depth: brew can exit 0 even when no package was actually
        // upgraded — the "Not upgrading X, latest already installed" branch
        // detected by BrewUpgradeStream tags those packages as `.failed`.
        // If brew claimed success but every tracked seed ended in `.failed`,
        // flip the overall outcome to failure so the user sees what happened
        // instead of "Done" over a package that's about to re-appear in the
        // next refresh.
        if succeeded, let progress = installProgress, !progress.packages.isEmpty {
            let allFailed = progress.packages.allSatisfy {
                if case .failed = $0.stage { return true } else { return false }
            }
            if allFailed {
                succeeded = false
                let reason: String = {
                    for pkg in progress.packages {
                        if case .failed(let failedReason) = pkg.stage { return failedReason }
                    }
                    return String(localized: "Homebrew did not perform any upgrade")
                }()
                installProgress?.finalError = reason
                failureReason = reason
            }
        }

        // Record what actually landed regardless of the overall verdict. brew
        // continues past a failing cask, so a run that exits non-zero can still
        // have upgraded most of the batch; keeping this inside `if succeeded`
        // threw that away and the queue summary under-reported the run.
        let upgraded = installProgress?.packages.filter { $0.stage == .done }.map(\.name) ?? []
        switch mode {
        case .install(let name), .uninstall(let name):
            // Not an upgrade: keep it out of `completedInCurrentRun` so the
            // queue summary does not claim "Upgraded foo" for a fresh install,
            // and say what actually happened right here instead.
            if succeeded {
                let template = if case .install = mode {
                    String(localized: "Installed %@.")
                } else {
                    String(localized: "Removed %@.")
                }
                postNotice(String(format: template, name))
            }
        case .singlePackage, .all:
            completedInCurrentRun.append(contentsOf: upgraded)
        }

        // Deliberately NOT `self.error`: PopoverView renders `error` as a
        // full-page state that replaces the package list, so a single failed
        // package used to hide the other N still pending. The modal already
        // carries the reason; the banner repeats it after the modal closes.
        if let failureReason, usesRawCommand {
            // A failed removal must never offer `brew upgrade` as its retry.
            let command = ([BrewExecutable.path] + arguments)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
                .joined(separator: " ")
            actionNotice = ActionNotice(
                message: failureReason,
                isError: true,
                terminalCommand: actionNeedsTerminal ? command : nil
            )
        } else if let failureReason {
            // "Upgraded 1 of 2" rather than a "%lld upgraded, %lld failed"
            // pair: the count is 1 in the common case (a single bad cask in a
            // batch) and an "x of y" frame reads correctly at every number in
            // both locales without needing plural variations on two arguments.
            let total = installProgress?.packages.count ?? 0
            self.upgradeFailureNotice = upgraded.isEmpty
                ? String(format: String(localized: "Upgrade failed: %@"), failureReason)
                : String(
                    format: String(localized: "Upgraded %lld of %lld — %@"),
                    Int64(upgraded.count), Int64(total), failureReason
                )
        }

        // Refresh in both outcomes. A failed batch can still have upgraded some
        // packages, so the list has to be re-read either way; the failure text
        // now lives in `upgradeFailureNotice`, which `refresh` does not clear.
        await refresh(force: true)
    }
}
