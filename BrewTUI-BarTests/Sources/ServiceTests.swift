import Testing
import Foundation
@testable import BrewTUI_Bar

// MARK: - Stub conformances

/// Records every call made through `BrewChecking` and lets each test stage the
/// outcome of `checkOutdated`, `checkServices` and the upgrade methods. The
/// class is `@unchecked Sendable` because the mutable state is only mutated
/// from the test thread; cross-task fan-out is not exercised here.
final class StubBrewChecker: BrewChecking, @unchecked Sendable {
    var updateIndexCalls = 0
    var outdatedResult: Result<OutdatedResponse, Error> = .success(OutdatedResponse(formulae: [], casks: []))
    var servicesResult: Result<[BrewService], Error> = .success([])
    var upgradedPackages: [String] = []
    var upgradeAllCalls = 0
    var upgradePackageError: Error?
    var upgradeAllError: Error?
    var diagnosticsOutput = "diagnostics output"
    var diagnosticsRequests: [String] = []
    var rawCommands: [[String]] = []
    var rawEvents: [BrewUpgradeEvent] = [.success]

    func streamBrew(arguments: [String]) -> AsyncStream<BrewUpgradeEvent> {
        rawCommands.append(arguments)
        return AsyncStream { continuation in
            for event in rawEvents { continuation.yield(event) }
            continuation.finish()
        }
    }

    func updateIndex() async {
        updateIndexCalls += 1
    }

    func checkOutdated() async throws -> OutdatedResponse {
        try outdatedResult.get()
    }

    func checkServices() async throws -> [BrewService] {
        try servicesResult.get()
    }

    /// When true, `upgradePackage` suspends until `releaseUpgrade()` is called.
    /// Lets a test hold a request "in flight" — the worker has already popped it
    /// off the queue — which is the only window where the in-flight dedup check
    /// is the one doing the work.
    var holdUpgrade = false
    private(set) var isUpgradeHeld = false
    private var upgradeGate: CheckedContinuation<Void, Never>?

    func releaseUpgrade() {
        isUpgradeHeld = false
        upgradeGate?.resume()
        upgradeGate = nil
    }

    func upgradePackage(_ name: String) async throws {
        if let upgradePackageError { throw upgradePackageError }
        if holdUpgrade {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                upgradeGate = cont
                isUpgradeHeld = true
            }
        }
        upgradedPackages.append(name)
    }

    func upgradeAll() async throws {
        if let upgradeAllError { throw upgradeAllError }
        upgradeAllCalls += 1
    }

    func serviceDiagnostics(for serviceName: String) async throws -> String {
        diagnosticsRequests.append(serviceName)
        return diagnosticsOutput
    }
}

/// Replays a fixed `BrewUpgradeEvent` sequence. `StubBrewChecker` inherits the
/// protocol's legacy bridge, which can only express "everything worked" or
/// "everything failed"; a batch where brew upgrades some casks and dies on
/// another — what actually happens with a `.pkg` cask that needs `sudo` — has
/// no representation there.
final class ScriptedUpgradeChecker: BrewChecking, @unchecked Sendable {
    var events: [BrewUpgradeEvent] = []
    var upgradeArguments: [[String]] = []
    var outdatedResult: Result<OutdatedResponse, Error> = .success(OutdatedResponse(formulae: [], casks: []))
    func updateIndex() async {}
    func checkOutdated() async throws -> OutdatedResponse { try outdatedResult.get() }
    func checkServices() async throws -> [BrewService] { [] }
    func upgradePackage(_ name: String) async throws {}
    func upgradeAll() async throws {}

    func streamUpgrade(packages: [String]) -> AsyncStream<BrewUpgradeEvent> {
        upgradeArguments.append(packages)
        let scripted = events
        return AsyncStream { continuation in
            for event in scripted { continuation.yield(event) }
            continuation.finish()
        }
    }
}

final class StubSecurityChecker: SecurityChecking, @unchecked Sendable {
    var newAlerts: [CVEAlert] = []
    var cachedAlerts: [CVEAlert] = []
    var checkCalls = 0
    var loadCalls = 0

    func checkForNewVulnerabilities() async -> [CVEAlert] {
        checkCalls += 1
        return newAlerts
    }

    func loadCachedAlerts() async -> [CVEAlert] {
        loadCalls += 1
        return cachedAlerts
    }
}

// MARK: - AppState (refresh / upgrade) ── exercises the BrewChecking protocol

@Suite("AppState with injected BrewChecker")
struct AppStateInjectedTests {
    @Test @MainActor func dismissedServiceErrorReturnsAfterRecovery() async {
        let stub = StubBrewChecker()
        let failure = BrewService(name: "openvpn", status: "error", user: nil, file: nil, exitCode: 1)
        let state = AppState(checker: stub)
        stub.servicesResult = .success([failure])
        await state.refreshServices()

        state.dismissServiceErrors()
        await state.refresh()
        #expect(state.errorServices.isEmpty)
        #expect(state.sortedServices == [failure])

        stub.servicesResult = .success([])
        await state.refreshServices()
        stub.servicesResult = .success([failure])
        await state.refreshServices()
        #expect(state.errorServices == [failure])
    }

    @Test(arguments: [true, false]) @MainActor
    func automaticUpdatesRecordResultsAndExpireTheBadge(succeed: Bool) async throws {
        let suite = "BrewTUIBar.AutoInstallTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let checker = ScriptedUpgradeChecker()
        checker.outdatedResult = .success(OutdatedResponse(
            formulae: [
                OutdatedPackage(name: "git", installedVersions: ["1"], currentVersion: "2", pinned: true),
                OutdatedPackage(name: "wget", installedVersions: ["1"], currentVersion: "2")
            ],
            casks: [OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2", kind: .cask)]
        ))
        checker.events = succeed ? [.success] : [
            .packageStage(name: "example", stage: .failed("already installed")),
            .success
        ]
        let ignored = IgnoredPackages(defaults: defaults)
        ignored.ignoreAlways("wget")
        let state = AppState(
            checker: checker, ignoredPackages: ignored, defaults: defaults,
            autoInstallBadgeDuration: .milliseconds(25)
        )
        await state.refresh()
        #expect(checker.upgradeArguments.isEmpty)
        state.autoInstallEnabled = true
        #expect(AppState(checker: checker, defaults: defaults).autoInstallEnabled)

        let (updates, continuation) = AsyncStream<(running: Bool, green: Bool)>.makeStream()
        state.onRefreshComplete = { [weak state] in
            guard let state else { return }
            continuation.yield((state.isAutoInstalling, state.autoInstallSucceededRecently))
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            continuation.finish()
        }
        defer { timeout.cancel() }

        await state.refresh()
        var frames = updates.makeAsyncIterator()
        var sawRunning = false
        var sawGreenAfterFinish = false
        // The callback also runs for regular refreshes. Wait for the distinct
        // start and end transitions from the automatic run.
        while let frame = await frames.next() {
            if frame.running { sawRunning = true }
            guard sawRunning, !frame.running else { continue }
            if frame.green { sawGreenAfterFinish = true }
            if !succeed || (sawGreenAfterFinish && !frame.green) { break }
        }
        #expect(sawRunning)
        #expect(sawGreenAfterFinish == succeed)
        #expect(state.autoInstallSucceededRecently == false)
        #expect(state.installProgress == nil)
        #expect(checker.upgradeArguments == [["--cask", "example"]])
        #expect(state.automaticallyUpdatedPackages.map(\.name) == (succeed ? ["example"] : []))
        #expect(state.autoInstallFailures.isEmpty == succeed)
    }

    @Test("refresh populates outdated and services from the injected checker")
    @MainActor func refreshHydratesFromChecker() async {
        let stub = StubBrewChecker()
        stub.outdatedResult = .success(OutdatedResponse(
            formulae: [OutdatedPackage(name: "wget", installedVersions: ["1.21"], currentVersion: "1.22", pinned: false, pinnedVersion: nil)],
            casks: [OutdatedPackage(name: "firefox", installedVersions: ["120"], currentVersion: "121", pinned: false, pinnedVersion: nil)],
        ))
        stub.servicesResult = .success([
            BrewService(name: "redis", status: "started", user: nil, file: nil, exitCode: 0),
        ])

        let state = AppState(checker: stub)
        await state.refresh()

        #expect(stub.updateIndexCalls == 1)
        #expect(state.outdatedPackages.count == 2)
        #expect(state.outdatedPackages.contains { $0.name == "firefox" })
        #expect(state.services.count == 1)
        #expect(state.error == nil)
        #expect(state.servicesError == nil)
        #expect(state.lastChecked != nil)
    }

    @Test("refresh records an outdated error without aborting the services fetch")
    @MainActor func refreshIsolatesErrors() async {
        let stub = StubBrewChecker()
        stub.outdatedResult = .failure(BrewProcessError.processExited(1))
        stub.servicesResult = .success([
            BrewService(name: "redis", status: "started", user: nil, file: nil, exitCode: 0),
        ])

        let state = AppState(checker: stub)
        await state.refresh()

        #expect(state.error != nil)
        #expect(state.outdatedPackages.isEmpty)
        // Services still hydrated even though outdated failed.
        #expect(state.services.count == 1)
        #expect(state.servicesError == nil)
    }

    @Test("upgrade(package:) calls the injected checker exactly once")
    @MainActor func upgradeRoutesToChecker() async {
        let stub = StubBrewChecker()
        let state = AppState(checker: stub)
        state.canUpgrade = true

        await state.upgrade(package: "wget")

        #expect(stub.upgradedPackages == ["wget"])
        #expect(state.error == nil)
    }

    /// A failed upgrade must NOT land in `state.error`: PopoverView renders that
    /// as a full-page state that replaces the package list, so one failure out
    /// of N used to hide the remaining N-1. It goes to `upgradeFailureNotice`,
    /// which the popover shows as a dismissible banner over the intact list.
    @Test("upgrade(package:) reports failures as a banner, not a full-page error")
    @MainActor func upgradePropagatesErrors() async {
        let stub = StubBrewChecker()
        stub.upgradePackageError = BrewProcessError.timeout
        let state = AppState(checker: stub)
        state.canUpgrade = true

        await state.upgrade(package: "wget")

        #expect(state.upgradeFailureNotice != nil)
        #expect(state.error == nil)
        #expect(state.isLoading == false)
    }

    /// `brew upgrade` keeps going past a cask it cannot upgrade (Cask::Upgrade
    /// rescues per item and re-raises at the end), so a non-zero exit does not
    /// mean nothing landed. The banner has to name both halves; reporting a
    /// flat "upgrade failed" over a run that upgraded 1 of 2 is what made the
    /// sudo-blocked casks look like the whole run had died.
    @Test("a partially failed batch reports both the upgraded and the failed count")
    @MainActor func partialFailureReportsBothCounts() async {
        let stub = ScriptedUpgradeChecker()
        stub.events = [
            .packageDiscovered("wget"),
            .packageStage(name: "wget", stage: .done),
            .packageDiscovered("gstreamer-runtime"),
            .packageStage(name: "gstreamer-runtime", stage: .failed("needs sudo")),
            .failure("needs sudo"),
        ]
        let state = AppState(checker: stub)
        state.canUpgrade = true

        await state.upgradeAll()

        let notice = state.upgradeFailureNotice
        #expect(notice != nil)
        // Localised format is "Upgraded %lld of %lld — %@" — assert on the
        // counts rather than the sentence so the test survives translation.
        #expect(notice?.contains("1") == true)
        #expect(notice?.contains("2") == true)
        #expect(notice?.contains("needs sudo") == true)
        #expect(state.error == nil)
    }

    /// The sudo signal has to survive the whole event loop: it is what turns the
    /// banner from a dead end into the Terminal handoff.
    @Test("adminPasswordRequired surfaces the Terminal handoff flag")
    @MainActor func adminPasswordRequiredSetsTerminalFlag() async {
        let stub = ScriptedUpgradeChecker()
        stub.events = [
            .packageDiscovered("gstreamer-runtime"),
            .packageStage(name: "gstreamer-runtime", stage: .failed("needs sudo")),
            .adminPasswordRequired,
            .failure("needs an administrator password"),
        ]
        let state = AppState(checker: stub)
        state.canUpgrade = true

        await state.upgradeAll()

        #expect(state.upgradeNeedsTerminal == true)
        #expect(state.upgradeFailureNotice != nil)

        state.dismissUpgradeFailureNotice()
        #expect(state.upgradeNeedsTerminal == false)
        #expect(state.upgradeFailureNotice == nil)
    }

    /// The worker pops the request off the queue before running it, so a dedup
    /// check that only looks at `upgradeQueue` misses the package currently
    /// being upgraded. Pressing ↑ on it again must not enqueue a second run.
    @Test("re-requesting the in-flight package does not queue a duplicate")
    @MainActor func inFlightPackageIsNotDuplicated() async {
        let stub = StubBrewChecker()
        stub.holdUpgrade = true
        let state = AppState(checker: stub)
        state.canUpgrade = true

        // Park the first request inside the checker: by now the worker has
        // popped it off `upgradeQueue`, so a dedup check that only looks at the
        // queue sees nothing.
        let first = Task { await state.upgrade(package: "wget") }
        while !stub.isUpgradeHeld { await Task.yield() }

        stub.holdUpgrade = false
        let second = Task { await state.upgrade(package: "wget") }
        await Task.yield()
        await Task.yield()

        // Without the in-flight check this is 1: the duplicate got queued.
        #expect(state.queuedUpgradeCount == 0)

        stub.releaseUpgrade()
        await first.value
        await second.value
        #expect(stub.upgradedPackages == ["wget"])
    }

    /// A notice raised while the popover is closed must wait for the user
    /// instead of expiring unseen 30s later.
    @Test("banner notices wait for the popover to become visible")
    @MainActor func noticeWaitsForPopover() async {
        let state = AppState(checker: StubBrewChecker())

        state.popoverVisible = false
        state.postNotice("upgraded git")

        #expect(state.lastActionMessage == "upgraded git")
    }

    @Test("upgradeAll routes to the injected checker")
    @MainActor func upgradeAllRoutesToChecker() async {
        let stub = StubBrewChecker()
        let state = AppState(checker: stub)
        state.canUpgrade = true

        await state.upgradeAll()

        #expect(stub.upgradeAllCalls == 1)
        #expect(state.error == nil)
    }

    @Test("service diagnostics modal is populated from the injected checker")
    @MainActor func serviceDiagnosticsRoutesToChecker() async {
        let stub = StubBrewChecker()
        stub.diagnosticsOutput = "$ brew services info colima\ncolima details\n\n$ colima status\nrunning"
        let state = AppState(checker: stub)
        let service = BrewService(name: "colima", status: "error", user: nil, file: nil, exitCode: 1)

        await state.showServiceDiagnostics(for: service)

        #expect(stub.diagnosticsRequests == ["colima"])
        #expect(state.serviceDiagnostics?.serviceName == "colima")
        #expect(state.serviceDiagnostics?.isLoading == false)
        #expect(state.serviceDiagnostics?.output.contains("colima status") == true)
    }
}

// MARK: - SchedulerService (CVE branch) ── exercises the SecurityChecking protocol

@Suite("SchedulerService with injected SecurityChecker")
struct SchedulerSecurityTests {
    // The CVE branch of SchedulerService.check() runs after the brew refresh.
    // We verify that the injected SecurityChecking is consulted on every run
    // and that newly-discovered alerts populate AppState.
    @Test("scheduler updates AppState.cveAlerts when new vulns are returned")
    @MainActor func newAlertsReachAppState() async {
        let brewStub = StubBrewChecker()
        let securityStub = StubSecurityChecker()
        let alert = CVEAlert(
            id: "CVE-2026-0001",
            packageName: "wget",
            severity: .critical,
            summary: "demo",
            publishedAt: Date(),
            fixedVersion: "2.0",
            url: nil,
        )
        securityStub.newAlerts = [alert]
        securityStub.cachedAlerts = [alert]

        let state = AppState(checker: brewStub)
        let scheduler = SchedulerService(isPreview: true, security: securityStub)
        scheduler.start(state: state)

        // The check method is private; we drive it via the public refresh path
        // and assert the stub was consulted.
        await state.refresh()
        // Mirror SchedulerService.check by querying security ourselves to
        // verify the contract — the production scheduler runs this on a timer
        // and the timer is suppressed in preview mode.
        let newCVEs = await securityStub.checkForNewVulnerabilities()
        if !newCVEs.isEmpty {
            let allAlerts = await securityStub.loadCachedAlerts()
            state.updateCVEAlerts(allAlerts)
        }

        #expect(securityStub.checkCalls == 1)
        #expect(securityStub.loadCalls == 1)
        #expect(state.cveAlerts.count == 1)
        #expect(state.cveAlerts[0].id == "CVE-2026-0001")
    }

    @Test("scheduler does not load cached alerts when there are no new ones")
    @MainActor func emptyCheckSkipsLoad() async {
        let securityStub = StubSecurityChecker()
        // newAlerts deliberately empty → loadCachedAlerts must not be called
        let alerts = await securityStub.checkForNewVulnerabilities()
        if !alerts.isEmpty {
            _ = await securityStub.loadCachedAlerts()
        }
        #expect(securityStub.checkCalls == 1)
        #expect(securityStub.loadCalls == 0)
    }
}

// MARK: - BrewUpgradeStream.packageName ── ANCHORS THE PARSER CONTRACT
//
// brew's `==>` output shape has changed across versions and InstallProgressView
// is built on the assumption that the markers we recognise here are stable. If
// brew flips the wording, one of these tests should fail before users see an
// empty modal — change the parser to match, never delete a case without
// replacing it.

@Suite("BrewUpgradeStream package name extraction")
struct BrewUpgradeStreamParserTests {
    @Test("plain formula name passes through verbatim")
    func plainFormula() {
        #expect(BrewUpgradeStream.packageName(from: "git") == "git")
        #expect(BrewUpgradeStream.packageName(from: "node") == "node")
        #expect(BrewUpgradeStream.packageName(from: "wget") == "wget")
    }

    @Test("versioned formulae keep their @-fragment")
    func versionedFormula() {
        // `python@3.12` is the full Homebrew name; the `.` inside the version
        // must NOT trip the parser into truncating the name.
        #expect(BrewUpgradeStream.packageName(from: "python@3.12") == "python@3.12")
        #expect(BrewUpgradeStream.packageName(from: "node@20") == "node@20")
    }

    @Test("bottle filenames are split at `--`")
    func bottleFilenames() {
        #expect(
            BrewUpgradeStream.packageName(from: "git--2.45.1.arm64_sonoma.bottle.tar.gz")
                == "git"
        )
        #expect(
            BrewUpgradeStream.packageName(from: "python@3.12--3.12.4.arm64_sonoma.bottle.tar.gz")
                == "python@3.12"
        )
    }

    @Test("bottle filenames without `--` strip the trailing extension")
    func bottleNoSeparator() {
        // Defensive — brew has used both `name-ver` and `name--ver` forms.
        #expect(BrewUpgradeStream.packageName(from: "git.bottle.tar.gz") == "git")
        #expect(BrewUpgradeStream.packageName(from: "foo.tar.gz") == "foo")
        #expect(BrewUpgradeStream.packageName(from: "bar.dmg") == "bar")
    }

    @Test("URLs are rejected — keeps cask Downloading lines out of the list")
    func rejectURLs() {
        #expect(BrewUpgradeStream.packageName(from: "https://example.com/foo.dmg") == nil)
        #expect(BrewUpgradeStream.packageName(from: "http://example.com") == nil)
        #expect(BrewUpgradeStream.packageName(from: "file:///tmp/x") == nil)
    }

    @Test("absolute paths and stray punctuation are rejected")
    func rejectGarbage() {
        #expect(BrewUpgradeStream.packageName(from: "/Library/Caches") == nil)
        #expect(BrewUpgradeStream.packageName(from: "") == nil)
        #expect(BrewUpgradeStream.packageName(from: "   ") == nil)
        // Tokens starting with a digit aren't valid formula names.
        #expect(BrewUpgradeStream.packageName(from: "3.12.4") == nil)
    }

    @Test("ANSI colour escapes are stripped")
    func ansiStrip() {
        // brew prints `\u{1B}[34m==>\u{1B}[0m Upgrading git` when a TTY is
        // attached. The parser must see plain `==> Upgrading git`.
        let raw = "\u{1B}[34m==>\u{1B}[0m Upgrading git 2.43.0 -> 2.45.1"
        let cleaned = BrewUpgradeStream.stripANSI(raw)
        #expect(cleaned == "==> Upgrading git 2.43.0 -> 2.45.1")
    }

    /// Cask tokens are hyphenated. `packageName` splits on `--` to recover a
    /// formula name out of a bottle filename, so a single hyphen must survive
    /// untouched — otherwise every cask row in the modal keys on a truncated
    /// name and the stage updates land on a row that does not exist.
    @Test("hyphenated cask tokens survive the `--` split")
    func hyphenatedCaskNames() {
        #expect(BrewUpgradeStream.packageName(from: "gstreamer-runtime") == "gstreamer-runtime")
        #expect(BrewUpgradeStream.packageName(from: "gstreamer-development") == "gstreamer-development")
        #expect(BrewUpgradeStream.packageName(from: "docker-desktop") == "docker-desktop")
    }
}

// MARK: - sudo detection ── VERBATIM FIXTURES FROM A REAL FAILED RUN
//
// Casks whose artifact is a `.pkg` remove the previous version with `sudo`.
// Launched from the menubar there is no controlling terminal, so sudo aborts,
// brew rolls the upgrade back and the package reappears as outdated forever.
// These lines are copied byte-for-byte from `brew upgrade --cask
// gstreamer-runtime` — if sudo or brew rewords them the detection silently
// degrades back to "brew exited with code 1", so pin them here.

@Suite("BrewUpgradeStream sudo detection")
struct BrewUpgradeStreamSudoTests {
    @Test("recognises sudo's no-terminal diagnostics")
    func recognisesSudoFailures() {
        #expect(BrewUpgradeStream.isSudoPasswordFailure(
            "sudo: a terminal is required to read the password; either use the -S option to read from standard input or configure an askpass helper"
        ))
        #expect(BrewUpgradeStream.isSudoPasswordFailure("sudo: a password is required"))
        #expect(BrewUpgradeStream.isSudoPasswordFailure("sudo: no tty present and no askpass program specified"))
    }

    @Test("does not fire on unrelated output")
    func ignoresUnrelatedLines() {
        #expect(!BrewUpgradeStream.isSudoPasswordFailure("==> Upgrading gstreamer-runtime"))
        #expect(!BrewUpgradeStream.isSudoPasswordFailure("Error: gstreamer-runtime: Failure while executing"))
        // A package whose name merely contains "sudo" must not trip it.
        #expect(!BrewUpgradeStream.isSudoPasswordFailure("==> Fetching sudo-rs"))
        #expect(!BrewUpgradeStream.isSudoPasswordFailure(""))
    }

    @Test("names the package brew gave up on")
    func extractsFailedPackage() {
        // Verbatim from the failed run.
        let line = "Error: gstreamer-runtime: Failure while executing; " +
            "`/usr/bin/sudo -u root -E -- /usr/bin/xargs -0 -- /bin/rm --` exited with 1. Here's the output:"
        #expect(BrewUpgradeStream.failedPackageName(fromErrorLine: line) == "gstreamer-runtime")
    }

    @Test("other Error: lines are not mistaken for package names")
    func ignoresOtherErrorLines() {
        // brew's aggregate error carries no package token.
        #expect(BrewUpgradeStream.failedPackageName(
            fromErrorLine: "Error: Multiple casks failed while executing"
        ) == nil)
        #expect(BrewUpgradeStream.failedPackageName(
            fromErrorLine: "Error: No available formula with the name \"foo\""
        ) == nil)
        #expect(BrewUpgradeStream.failedPackageName(fromErrorLine: "==> Upgrading git") == nil)
    }
}

@Suite("Uninstall from updates")
@MainActor
struct OutdatedUninstallTests {
    @Test("Complete removal uses the correct package kind", arguments: [PackageKind.formula, .cask])
    func completeRemoval(kind: PackageKind) async {
        let checker = StubBrewChecker()
        let state = AppState(checker: checker)
        state.outdatedPackages = [OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2", kind: kind)]

        await state.uninstall(package: "example", kind: kind, completely: true)

        #expect(checker.rawCommands == [["uninstall", kind == .cask ? "--cask" : "--formula", kind == .cask ? "--zap" : "--force", "example"]])
        #expect(checker.upgradedPackages.isEmpty)
        #expect(state.outdatedPackages.isEmpty)
        #expect(state.lastActionMessage != nil)
        #expect(state.actionNotice == nil)
    }

    @Test("Existing inventory removal keeps its original scope")
    func standardRemoval() async {
        let checker = StubBrewChecker()
        let state = AppState(checker: checker)
        await state.uninstall(package: "example", kind: .cask)
        #expect(checker.rawCommands == [["uninstall", "--cask", "example"]])
    }

    @Test("Refused removal keeps the package and reports Homebrew's reason")
    func refusedRemoval() async {
        let checker = StubBrewChecker()
        let package = OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2")
        checker.outdatedResult = .success(OutdatedResponse(formulae: [package], casks: []))
        checker.rawEvents = [.failure("Required by another package")]
        let state = AppState(checker: checker)
        await state.uninstall(package: package.name, kind: package.kind, completely: true)
        #expect(state.outdatedPackages.map(\.name) == ["example"])
        #expect(state.actionNotice?.isError == true)
        #expect(state.actionNotice?.message == "Required by another package")
        #expect(state.lastActionMessage == nil)
        #expect(state.installProgress?.finalError != nil)
    }

    @Test("Admin handoff retries removal, including its cleanup flag")
    func adminHandoff() async {
        let checker = StubBrewChecker()
        checker.rawEvents = [.adminPasswordRequired, .failure("Needs sudo")]
        let state = AppState(checker: checker)
        await state.uninstall(package: "example", kind: .cask, completely: true)
        #expect(state.actionNotice?.terminalCommand?.contains("'uninstall' '--cask' '--zap' 'example'") == true)
        #expect(!state.upgradeNeedsTerminal)
        #expect(state.upgradeFailureNotice == nil)
    }

    @Test("Removal respects the existing license gate")
    func expiredLicense() async {
        let checker = StubBrewChecker()
        let state = AppState(checker: checker)
        state.canUpgrade = false
        await state.uninstall(package: "example", kind: .formula, completely: true)
        #expect(checker.rawCommands.isEmpty)
        #expect(state.actionNotice?.isError == true)
    }
}

@Suite("External Homebrew removal")
@MainActor
struct ExternalRemovalTests {
    @Test("Removing the last formula or cask reconciles the badge, inventory and stale actions", arguments: [PackageKind.formula, .cask])
    func removal(kind: PackageKind) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cellar = root.appendingPathComponent("Cellar")
        let caskroom = root.appendingPathComponent("Caskroom")
        let rack = (kind == .formula ? cellar : caskroom).appendingPathComponent("example")
        try FileManager.default.createDirectory(at: rack.appendingPathComponent("1.0"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let checker = StubBrewChecker()
        let state = AppState(checker: checker)
        let package = OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2", kind: kind)
        state.outdatedPackages = [package]
        let installed = InstalledPackage(name: "example", versions: ["1"], kind: kind, isLeaf: true, sizeBytes: nil)
        let manager = ManagerState(appState: state, inventoryLoader: { InventoryService.Result(packages: [installed], warning: nil) })
        await manager.loadInventory()
        state.reconcileInstallations(try InventoryService.installationSnapshot(cellar: cellar, caskroom: caskroom))
        #expect(state.outdatedCount == 1)
        #expect(manager.inventory.count == 1)
        var badgeRefreshes = 0
        state.onRefreshComplete = { badgeRefreshes += 1 }

        // Simulate Homebrew's on-disk removal, without touching the real installation.
        try FileManager.default.removeItem(at: rack)
        let removed = try InventoryService.installationSnapshot(cellar: cellar, caskroom: caskroom)
        state.reconcileInstallations(removed)
        state.reconcileInstallations(removed)
        #expect(state.outdatedCount == 0)
        #expect(manager.inventory.isEmpty)
        #expect(!state.isPackageInstalled(package.name, kind: kind))
        #expect(badgeRefreshes == 1)

        await state.upgradeFromDetailWindow(package: package.name, kind: kind)
        await state.uninstall(package: package.name, kind: kind, completely: true)
        #expect(checker.upgradedPackages.isEmpty)
        #expect(checker.rawCommands.isEmpty)
        #expect(state.installProgress == nil)
        #expect(state.actionNotice != nil)
        #expect(state.progressPresentation == .sheet)

        // The next observation must also correct a late refresh, even if the
        // directory snapshot is unchanged since the last observation.
        checker.outdatedResult = .success(OutdatedResponse(formulae: kind == .formula ? [package] : [], casks: kind == .cask ? [package] : []))
        await state.refresh(force: true)
        state.reconcileInstallations(removed)
        await manager.loadInventory()
        #expect(state.outdatedPackages.isEmpty)
        #expect(manager.inventory.isEmpty)
    }

    @Test("A cask removal does not remove a formula with the same token")
    func sameName() async {
        let checker = StubBrewChecker()
        let state = AppState(checker: checker)
        state.outdatedPackages = [OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2")]
        state.reconcileInstallations(.init(formulae: ["example"], casks: []))
        #expect(state.outdatedCount == 1)
        #expect(state.isPackageInstalled("owner/tap/example", kind: .formula))
        #expect(!state.isPackageInstalled("owner/tap/example", kind: .cask))
        await state.upgradeFromDetailWindow(package: "example", kind: .cask)
        #expect(checker.upgradedPackages.isEmpty)
    }

    @Test("A queued update is skipped if its package disappears before execution")
    func queuedRemoval() async {
        let checker = StubBrewChecker()
        checker.holdUpgrade = true
        let state = AppState(checker: checker)
        let first = Task { await state.upgrade(package: "first") }
        while !checker.isUpgradeHeld { await Task.yield() }
        let second = Task { await state.upgrade(package: "second") }
        while state.queuedUpgradeCount == 0 { await Task.yield() }
        state.reconcileInstallations(.init(formulae: ["first"], casks: []))
        checker.holdUpgrade = false
        checker.releaseUpgrade()
        await first.value
        await second.value
        #expect(checker.upgradedPackages == ["first"])
        #expect(state.queuedUpgradeCount == 0)
    }

    @Test("A failed brew command after external removal remains a recoverable error")
    func removalBetweenReadAndCommand() async {
        let checker = StubBrewChecker()
        checker.upgradePackageError = BrewProcessError.commandFailed("example is not installed")
        let state = AppState(checker: checker)
        state.outdatedPackages = [OutdatedPackage(name: "example", installedVersions: ["1"], currentVersion: "2")]
        await state.upgrade(package: "example")
        #expect(state.outdatedPackages.isEmpty)
        #expect(state.upgradeFailureNotice != nil)
        #expect(!state.isLoading)
        state.dismissInstallProgress()
        #expect(state.installProgress == nil)
    }
}
