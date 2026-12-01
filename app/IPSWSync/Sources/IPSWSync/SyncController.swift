import AppKit
import Foundation
import Observation
import UserNotifications

/// Drives the engine for the interface: what is running, what it found, and
/// when it should run next.
@MainActor
@Observable
final class SyncController {
    static let shared = SyncController()

    private(set) var transfers: [Transfer] = []
    private(set) var log: [LogEntry] = []
    private(set) var running = false {
        didSet {
            if running { currentRunID = UUID() }
            guard oldValue, !running else { return }
            currentRunID = nil
            // Whatever a run did not reach is over with it. Left as
            // "waiting", it was counted in the queue long after the run
            // had finished.
            for index in transfers.indices {
                switch transfers[index].state {
                case .waiting, .queued, .checking, .downloading, .verifying:
                    transfers[index].state = .skipped(String(localized: "not reached"))
                    transfers[index].finishedAt = .now
                default: break
                }
            }
        }
    }
    private(set) var knownDevices: [Platform: [Firmware]] = [:]
    /// Image id → "27.0 (24A437)": the build each row would be kept at.
    private(set) var latest: [String: String] = [:]
    private(set) var nextRun: Date?

    /// Where the whole run stands, for the bar above the per-file list.
    var overall: (done: Int, total: Int, fraction: Double, received: Int64, expected: Int64) {
        let done = transfers.filter { if case .done = $0.state { return true } else { return false } }.count
        let expected = transfers.reduce(Int64(0)) { $0 + max($1.total, $1.received) }
        let received = transfers.reduce(Int64(0)) { partial, transfer in
            if case .done = transfer.state { return partial + max(transfer.total, transfer.received) }
            return partial + transfer.received
        }
        let fraction = expected > 0 ? Double(received) / Double(expected) : 0
        return (done, transfers.count, min(1, fraction), received, expected)
    }

    private let engine = SyncEngine()
    let updater = Updater()
    /// Apple itself, watched so a build is known when it ships rather than
    /// when the catalog next catches up.
    let watch = ReleaseWatch()
    private let settings = Settings.shared
    private var timer: Timer?
    private var lastBooked: Date?
    /// How many short-notice retries have been made since the last clean run.
    private var retries = 0

    init() {
        // What happened before this launch, including every run made while
        // the app was silent.
        log = RunJournal.shared.recent(300)
        // The schedule is the app's, not the window's. It used to be set up
        // by the main window as it appeared, and an app started silently
        // never shows that window — so no run was ever booked, and nothing
        // was fetched until someone happened to open it.
        Task { @MainActor [weak self] in
            self?.scheduleNext(catchUpIfMissed: true)
            self?.startWatching()
        }
        NotificationCenter.default.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // A Mac asleep at the appointed time gets its run on waking.
            Task { @MainActor in self?.scheduleNext(catchUpIfMissed: true) }
        }
        NotificationCenter.default.addObserver(
            forName: .ipswSyncNow, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.run() }
        }
    }

    /// Held from launch to quit. An app with no Dock icon and no window is
    /// what macOS naps hardest: its timers are stretched from minutes to
    /// hours, its network is throttled, and it may be quit outright to save
    /// memory — the silent app was asleep far more than it was running. This
    /// says it is doing work the person asked for, so it runs like any app
    /// with a window open. The Mac may still sleep; a run in progress holds
    /// that off on its own.
    @ObservationIgnored private var lifetime: NSObjectProtocol?

    /// Everything the app does in the background, begun once at launch by the
    /// app delegate — never by a window, which a silent launch never shows.
    func start() {
        guard lifetime == nil else { return }
        lifetime = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Keeping restore images up to date on a schedule")
        ProcessInfo.processInfo.disableAutomaticTermination("Keeping restore images up to date on a schedule")
        // Each of these can wait on something outside the app — the
        // notification service, the network — so none of them is allowed to
        // hold up the ones after it.
        Task.detached {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
        // Apple's page, watched from here on, so a build posted this afternoon
        // is announced, and fetched, this afternoon.
        watch.begin(with: self)
        // Left running for weeks, the app would otherwise only look for its
        // own updates after a sync.
        if settings.shouldCheckForUpdateAtLaunch() {
            Task { await updater.check(installAutomatically: true) }
        }
        settings.hasLaunchedBefore = true
        note(.detail, settings.isHidden
             ? String(localized: "Started silently; running in the background.")
             : String(localized: "Started."))
    }

    /// Load the device list so the interface can offer it.
    func loadDevices() async {
        for platform in Platform.allCases {
            do {
                knownDevices[platform] = try await engine.wantedFirmwares(platform, devices: nil)
                for release in (try? await engine.latestReleases(platform)) ?? [] {
                    let label = "\(release.versionLabel ?? release.version) (\(release.build))"
                    for image in release.firmwares { latest[image.id] = label }
                }
            } catch {
                // Starting hidden closes the window, which cancels this; that is
                // not something to report as a failure.
                guard !isCancellation(error) else { return }
                note(.warning, String(format: String(localized: "Could not read the %1$@ catalog: %2$@"), platform.title, error.localizedDescription))
            }
        }
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    func scheduleNext(catchUpIfMissed: Bool = false) {
        timer?.invalidate()
        nextRun = settings.nextRun()
        guard let nextRun else { return }
        if catchUpIfMissed, settings.missedRun() {
            note(.info, String(localized: "Catching up on a run that was missed."))
            Task { await run() }
        }
        let fires = Timer(fire: nextRun, interval: 0, repeats: false) { [weak self] _ in
            // The run books what comes after it — the next regular run, or a
            // retry in a quarter of an hour. Booking again here overwrote the
            // retry with tomorrow.
            Task { @MainActor in await self?.run() }
        }
        fires.tolerance = 60
        RunLoop.main.add(fires, forMode: .common)
        timer = fires
        if nextRun != lastBooked {
            lastBooked = nextRun
            note(.detail, String(format: String(localized: "Next run %@."),
                               nextRun.formatted(date: .abbreviated, time: .shortened)))
        }
    }

    /// A look every few minutes at whether a run was due and did not happen.
    ///
    /// A timer is only as good as the process holding it. A Mac asleep at the
    /// hour, an app napped by the system for having no window, a booking lost
    /// when something rescheduled — each used to mean no run until the next
    /// one, and a silent app gave no sign of it. This notices and catches up.
    private func startWatching() {
        let watch = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.running, self.settings.missedRun() else { return }
                self.note(.info, String(localized: "A run was due and had not happened; running it now."))
                await self.run()
            }
        }
        watch.tolerance = 60
        RunLoop.main.add(watch, forMode: .common)
    }

    func run() async {
        guard !running else { return }
        running = true
        // An app with no window is exactly what the system naps: timers
        // stretched, the network throttled, a ten-gigabyte transfer crawling.
        // Held for the length of the run, and no longer.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Keeping restore images up to date")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        transfers = []
        note(.start, String(localized: "Sync started."))
        var attempted = 0
        var unreachable = 0
        // Asked once for the whole run rather than once per platform, since it
        // is one page covering all of them.
        let fromApple = settings.portalFeedsSync ? await watch.look(announce: false, force: true) : []
        // One run, not seven. The platforms used to be synced one after the
        // other, so the iPads sat at nothing until every iPhone was in and the
        // bar started over each time; the list of what to do was only ever a
        // seventh of the truth. They go together now, and the number of
        // transfers sharing the line is held by the engine for all of them.
        await engine.beginRun(concurrently: settings.maxConcurrent)
        var folders: [(Platform, URL)] = []
        for platform in Platform.allCases {
            guard let folder = settings.folder(for: platform) else {
                note(.warning, String(format: String(localized: "No folder chosen for %@; skipped."), platform.title))
                continue
            }
            folders.append((platform, folder))
        }
        attempted = folders.count
        unreachable = await withTaskGroup(of: Bool.self) { group in
            for (platform, folder) in folders {
                group.addTask { [engine, settings] in
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    do {
                        try await engine.sync(
                            platform: platform, into: folder,
                            devices: settings.everyDevice ? nil : settings.selectedDevices,
                            alongside: await self.portalFirmwares(fromApple, for: platform),
                            prune: settings.prune,
                            concurrently: settings.maxConcurrent,
                            report: { [weak self] transfer in self?.update(transfer) },
                            log: { [weak self] entry in self?.record(entry, platform: platform) }
                        )
                        return false
                    } catch {
                        await self.note(.bad, error.localizedDescription)
                        return true
                    }
                }
            }
            var failed = 0
            for await didFail in group where didFail { failed += 1 }
            return failed
        }
        // A run that reached nothing is not a run. Leaving the mark alone keeps
        // it counted as missed, so plugging the drive in earns a catch-up rather
        // than a wait until tomorrow.
        if attempted == 0 || unreachable < attempted { settings.lastRun = .now }
        if unreachable == 0, !transfers.contains(where: { if case .failed = $0.state { return true } else { return false } }) {
            retries = 0
        }
        running = false
        // The app updates itself on the same daily rhythm as the catalog.
        if settings.autoUpdate { await updater.check(installAutomatically: true) }
        let failures = transfers.filter { if case .failed = $0.state { return true } else { return false } }
        let fetched = transfers.filter { if case .done(let had) = $0.state { return !had } else { return false } }
        let failed = failures.count + unreachable
        note(failed == 0 ? .good : .bad, summary(fetched: fetched.count, failed: failed))
        notify(fetched: fetched.count, failed: failed)
        // A run that came up short does not wait for the next scheduled one.
        // The engine already tried three times inside the run; this is for the
        // line that is down for the minute rather than the second.
        if failed > 0, settings.retrySoon, settings.scheduleEnabled {
            scheduleRetry()
        } else {
            scheduleNext()
        }
    }

    /// Come back in a quarter of an hour, doubling up to four hours, until a
    /// run finishes with nothing failed or the next scheduled one comes first.
    private func scheduleRetry() {
        retries = min(retries + 1, 5)
        let minutes = min(15 * pow(2, Double(retries - 1)), 240)
        let when = Date.now.addingTimeInterval(minutes * 60)
        // Never later than the run that was coming anyway.
        guard let due = settings.nextRun(), when < due else { scheduleNext(); return }
        timer?.invalidate()
        nextRun = when
        note(.info, String(format: String(localized: "Some files did not arrive; trying again at %@"),
                           when.formatted(date: .omitted, time: .shortened)))
        let fires = Timer(fire: when, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                await self?.run()
            }
        }
        RunLoop.main.add(fires, forMode: .common)
        timer = fires
    }

    func cancel() { Task { await engine.cancel() } }

    /// The catalog's own view of which devices each image covers, for reading
    /// the sources that publish one but not the other.
    func deviceIndex() async -> DeviceIndex {
        var index = DeviceIndex()
        for platform in Platform.allCases {
            if let known = try? await engine.deviceIndex(platform) { index.formUnion(known) }
        }
        return index
    }

    /// What of Apple's offering belongs in one platform's folder, with the
    /// pre-release builds left out unless they were asked for.
    private func portalFirmwares(_ builds: [Build], for platform: Platform) -> [Firmware] {
        builds
            .filter { settings.portalIncludesBetas || !$0.isBeta }
            .flatMap { $0.firmwares(for: platform) }
    }

    /// Every build Apple is offering right now, as the picker wants them.
    func liveReleases(_ platform: Platform) async -> [Release] {
        await watch.look(announce: false, force: true)
            .compactMap { build -> Release? in
                let firmwares = build.firmwares(for: platform)
                guard !firmwares.isEmpty else { return nil }
                return Release(id: build.id, version: build.title, build: build.build,
                               releasedAt: build.at, firmwares: firmwares)
            }
    }

    /// The watch found something. Say so in the log, and fetch it if that is
    /// what was asked for — a build posted at noon is on the drive by one.
    func arrived(_ fresh: [Build]) {
        for build in fresh {
            note(.good, build.isDownloadable
                 ? String(format: String(localized: "Apple is now offering %1$@ (%2$@)."), build.title, build.build)
                 : String(format: String(localized: "Apple announced %1$@ (%2$@); there is nothing to download yet."), build.title, build.build))
        }
        guard settings.portalFeedsSync, !running else { return }
        Task { await fetchArrivals(fresh) }
    }

    /// Fetch what just appeared, into each platform's own folder. Nothing is
    /// pruned: this is an arrival, not a run.
    private func fetchArrivals(_ fresh: [Build]) async {
        guard !running else { return }
        running = true
        transfers = []
        defer { running = false }
        for platform in Platform.allCases {
            let wanted = portalFirmwares(fresh, for: platform).filter { firmware in
                settings.everyDevice
                || !settings.selectedDevices.isDisjoint(with: firmware.devices)
            }
            guard !wanted.isEmpty, let folder = settings.folder(for: platform) else { continue }
            do { try await engine.checkVolume(folder) } catch {
                note(.warning, error.localizedDescription)
                continue
            }
            let scoped = folder.startAccessingSecurityScopedResource()
            await engine.fetchChosen(
                wanted, into: folder, concurrently: settings.maxConcurrent,
                report: { [weak self] transfer in self?.update(transfer) },
                log: { [weak self] entry in self?.record(entry) })
            if scoped { folder.stopAccessingSecurityScopedResource() }
        }
    }

    /// Read what is on the drive against Apple's own checksums. The daily run
    /// trusts the record of having checked; this does not.
    func verify() async {
        guard !running else { return }
        running = true
        transfers = []
        note(.start, String(localized: "Checking what is already here against Apple's checksums."))
        await engine.beginRun(concurrently: settings.maxConcurrent)
        var folders: [(Platform, URL)] = []
        for platform in Platform.allCases {
            if let folder = settings.folder(for: platform) { folders.append((platform, folder)) }
        }
        // One platform after another, iPhone first, each newest device first.
        // They used to go all at once, sharing one limit on how many were
        // hashed — so the same few checks ran either way, but which ones was
        // a scramble of every folder, and the list read in no order at all.
        for (platform, folder) in folders {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            do {
                try await engine.verify(
                    platform, in: folder,
                    concurrently: min(max(settings.maxConcurrent, 1), 4),
                    report: { [weak self] transfer in self?.update(transfer) },
                    log: { [weak self] entry in self?.record(entry, platform: platform) })
            } catch {
                note(.bad, error.localizedDescription)
            }
            if await engine.isCancelled { break }
        }
        running = false
    }

    /// Fetch builds the person picked by hand. Nothing is pruned: a build asked
    /// for on purpose must not take another one away.
    func download(_ firmwares: [Firmware], into folder: URL) async {
        guard !running else { return }
        running = true
        transfers = []
        // Asked before anything is announced, so a missing drive reads as the
        // refusal it is rather than as a download that started.
        do { try await engine.checkVolume(folder) } catch {
            note(.bad, error.localizedDescription)
            running = false
            return
        }
        note(.info, String(format: String(localized: "Downloading %1$lld file(s) into %2$@"), firmwares.count, folder.path(percentEncoded: false)))
        let scoped = folder.startAccessingSecurityScopedResource()
        await engine.fetchChosen(
            firmwares, into: folder, concurrently: settings.maxConcurrent,
            report: { [weak self] transfer in self?.update(transfer) },
            log: { [weak self] entry in self?.record(entry) }
        )
        if scoped { folder.stopAccessingSecurityScopedResource() }
        running = false
        let failures = transfers.filter { if case .failed = $0.state { return true } else { return false } }
        note(failures.isEmpty ? .good : .bad,
             failures.isEmpty
             ? String(localized: "Finished.")
             : String(format: String(localized: "Finished with %lld failure(s)."), failures.count))
    }

    /// Every build the catalog knows, for the picker.
    func everyBuild(_ platform: Platform, channel: Channel) async throws -> [Release] {
        try await engine.everyBuild(platform, channel: channel)
    }

    private func summary(fetched: Int, failed: Int) -> String {
        if failed > 0 {
            return String(format: String(localized: "Finished with %1$lld failure(s); %2$lld downloaded."), failed, fetched)
        }
        return fetched == 0
            ? String(localized: "Everything was already up to date.")
            : String(format: String(localized: "Downloaded %lld file(s)."), fetched)
    }

    private func update(_ incoming: Transfer) {
        var transfer = incoming
        switch transfer.state {
        case .done, .failed, .skipped: transfer.finishedAt = transfer.finishedAt ?? .now
        default: transfer.finishedAt = nil
        }
        if let index = transfers.firstIndex(where: { $0.id == transfer.id }) {
            // Progress is reported from inside the transfer or the hash, and
            // those reports hop to the main actor on their own — so one can
            // arrive after the report that the file is done, and put a
            // finished row back under "Now", where it stayed. Nothing starts
            // again once it is done within a run, so a late report is dropped.
            if case .done = transfers[index].state {
                if case .done = transfer.state {} else { return }
            }
            transfers[index] = transfer
        } else {
            transfers.append(transfer)
        }
    }

    /// Every line goes to the screen and to disk, so a run that happened
    /// while the app was silent is still there when someone looks.
    private var currentRunID: UUID?

    private func record(_ incoming: LogEntry, platform: Platform? = nil) {
        var entry = incoming
        entry.platform = platform ?? entry.platform
        entry.runID = currentRunID
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
        log.append(entry)
        RunJournal.shared.append(entry)
    }

    private func note(_ kind: LogEntry.Kind, _ message: String) {
        record(LogEntry(kind: kind, message: message))
    }

    private func notify(fetched: Int, failed: Int) {
        let content = UNMutableNotificationContent()
        content.title = "IPSW Sync"
        content.body = summary(fetched: fetched, failed: failed)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
