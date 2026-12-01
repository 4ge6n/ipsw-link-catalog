import CryptoKit
import Foundation

/// What one file is doing right now, for the progress list.
struct Transfer: Identifiable, Sendable {
    enum State: Sendable, Equatable {
        /// Not started. `queued` is narrower: it is in the line for a place
        /// on the wire, with everything before the transfer already done.
        case waiting, checking, queued, downloading, verifying
        case done(alreadyHad: Bool)
        case failed(String)
        /// Finished without being fetched, and not because anything went
        /// wrong: stopped, left for Finder to finish, or not reached before
        /// the run ended. It used to be put back to "waiting", where it was
        /// counted in the queue long after the run was over.
        case skipped(String)
    }
    let id: String
    let name: String
    let device: String
    var received: Int64 = 0
    var total: Int64 = 0
    var state: State = .waiting
    var startedAt: Date = .now
    /// When it reached done, failed or skipped, for listing what finished
    /// most recently first.
    var finishedAt: Date?
    var resumedFrom: Int64 = 0

    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    /// Measured from where the transfer resumed, so a resumed file reports its real rate.
    var bytesPerSecond: Double {
        let elapsed = Date.now.timeIntervalSince(startedAt)
        return elapsed > 0 ? Double(received - resumedFrom) / elapsed : 0
    }
    var eta: TimeInterval? {
        let rate = bytesPerSecond
        guard rate > 0, total > received else { return nil }
        return Double(total - received) / rate
    }
}

/// A line in the run log.
struct LogEntry: Identifiable, Sendable {
    /// `start` opens a run, so the log can be read one run at a time.
    /// `detail` is the routine — a file already here, which folder is being
    /// looked at — shown only when every line is asked for. A run over a
    /// hundred images used to be a hundred "Already have" lines around the
    /// two that mattered.
    enum Kind: Sendable { case start, detail, info, good, warning, bad }
    let id = UUID()
    let at: Date
    let kind: Kind
    let message: String

    /// Filled in by the controller so concurrent platforms can be told
    /// apart in the log and in an exported journal.
    var platform: Platform?
    var runID: UUID?

    init(kind: Kind, message: String, at: Date = .now, platform: Platform? = nil) {
        self.platform = platform
        self.kind = kind
        self.message = message
        self.at = at
    }
}

actor SyncEngine {
    private let catalog: CatalogClient
    let session: URLSession
    private var cancelled = false
    /// The same answer, readable from the transfer's delegate, which is handed
    /// chunks on a queue of URLSession's choosing and cannot await an actor.
    private let stopped = Flag()
    /// How many downloads may run at once. Held by the engine rather than by
    /// one platform's run, so seven folders syncing at the same time still add
    /// up to the number that was asked for.
    let downloads = Gate()
    /// How many files are hashed at once when the whole drive is checked.
    let hashing = Gate(limit: 3)
    /// Bytes set aside on each drive for transfers that are writing now.
    private var claimed: [String: Int64] = [:]

    /// Set room aside for a transfer, or say there is none. Checked against
    /// what is free less what every other running transfer is about to
    /// write, and a margin that is never given away.
    func claimRoom(_ bytes: Int64, in folder: URL) -> Bool {
        claimRoom(bytes, in: folder, replacing: []).held
    }

    /// Set room aside, giving back the builds this one replaces if — and only
    /// if — that is what it takes. One step inside the actor: the room a
    /// removal frees is claimed before any other transfer can look, and
    /// nothing is removed unless the claim then succeeds.
    func claimRoom(_ bytes: Int64, in folder: URL, replacing old: [URL]) -> (held: Bool, removed: [String]) {
        guard bytes > 0 else { return (true, []) }
        let drive = volume(of: folder)
        guard let free = freeSpace(at: folder) else { return (true, []) }
        let held = claimed[drive] ?? 0
        if bytes + held + Self.spareRoom <= free {
            // Room enough without touching anything: the old builds stay
            // until the end of the run, as they always have.
            claimed[drive] = held + bytes
            return (true, [])
        }
        let back = old.compactMap { fileSize($0) }.reduce(0, +)
        guard back > 0, bytes + held + Self.spareRoom <= free + back else { return (false, []) }
        var removed: [String] = []
        for file in old where (try? FileManager.default.removeItem(at: file)) != nil {
            VerifiedStore.shared.forget(file)
            removed.append(file.lastPathComponent)
        }
        claimed[drive] = held + bytes
        return (true, removed)
    }

    func releaseRoom(_ bytes: Int64, in folder: URL) {
        guard bytes > 0 else { return }
        let drive = volume(of: folder)
        claimed[drive] = max(0, (claimed[drive] ?? 0) - bytes)
    }

    init(catalog: CatalogClient = CatalogClient()) {
        self.catalog = catalog
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        // A ten-gigabyte transfer over a slow line must not be cut short.
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        self.session = URLSession(configuration: configuration)
    }

    func cancel() { cancelled = true; stopped.set(true) }

    /// Readable from the transfer itself, which runs outside the actor.
    var isCancelled: Bool { cancelled }

    func resetCancellation() { cancelled = false; stopped.set(false) }

    /// Start a run: clear any earlier Stop and set how many transfers may share
    /// the line. Called once for the whole run, because the platforms are
    /// synced together and a limit each would be seven times the limit.
    func beginRun(concurrently limit: Int) async {
        resetCancellation()
        await downloads.setLimit(limit)
    }

    /// Read by the delegate between chunks, so Stop reaches the transfer that
    /// is actually running rather than only the gap before the next file.
    nonisolated var stopRequested: @Sendable () -> Bool {
        let flag = stopped
        return { flag.value }
    }

    /// Bring one folder in step with the newest signed builds for a platform.
    func sync(
        platform: Platform,
        into folder: URL,
        devices: Set<String>?,
        /// Builds from Apple's own page, which the catalog may not carry yet.
        alongside extra: [Firmware] = [],
        prune: Bool,
        concurrently limit: Int,
        report: @escaping @Sendable @MainActor (Transfer) -> Void,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async throws {
        await log(LogEntry(kind: .detail, message: "\(platform.title) → \(folder.path(percentEncoded: false))"))
        try checkVolume(folder)
        var wanted = try await wantedFirmwares(platform, devices: devices)
        // The same image can be in both; the catalog's copy carries a checksum,
        // so that is the one kept.
        let known = Set(wanted.map(\.filename))
        wanted += extra.filter { firmware in
            !known.contains(firmware.filename)
            && (devices.map { !$0.isDisjoint(with: firmware.devices) } ?? true)
        }
        // Newest device first, so what is most likely to be needed is what
        // arrives first; the catalog lists them in its own order.
        wanted.sort { one, other in
            Firmware.comesFirst(one.filename, other.filename, devices: { name in
                name == one.filename ? one.devices : other.devices
            })
        }
        guard !wanted.isEmpty else {
            // Not a warning: a platform with none of the chosen devices on
            // it has nothing to do, and four of these per run read as four
            // things gone wrong.
            await log(LogEntry(kind: .detail, message: String(format: String(localized: "%@: none of the chosen devices"), platform.title)))
            return
        }
        // The actor only coordinates; the transfers themselves are nonisolated
        // so the chosen number of them genuinely run at once.
        // Read once, and used twice: to decide what a new build replaces, and
        // to count the room those will give back when it does.
        let index = prune ? ((try? await deviceIndex(platform)) ?? DeviceIndex()) : nil
        // A run used to be one attempt each: a file that lost its connection
        // was left failed until the same time tomorrow, and a drive could sit
        // for days a few files short. What the line dropped is asked for again
        // before the run is called done.
        // The whole list in the queue before anything starts. A file used to
        // appear only when its turn came, so of seventy-five waiting, two
        // were ever visible.
        for firmware in wanted {
            var waiting = Transfer(id: firmware.id, name: firmware.filename, device: firmware.name)
            waiting.state = .waiting
            await report(waiting)
        }
        var remaining = wanted
        var landed: [Firmware] = []
        var noRoom: [Firmware] = []
        for round in 1...3 {
            let pass = await fetchEach(remaining, into: folder, reclaiming: index,
                                       concurrently: limit, report: report, log: log)
            landed += pass.landed
            noRoom += pass.noRoom
            remaining = pass.again
            guard !remaining.isEmpty, !cancelled, round < 3 else { break }
            let pause = Double(round) * 20
            await log(LogEntry(kind: .warning, message: String(format: String(localized: "%1$lld file(s) did not arrive; trying again in %2$.0f seconds"),
                                                               remaining.count, pause)))
            try? await Task.sleep(for: .seconds(pause))
        }
        // What did not fit while the others were writing gets another go once
        // they are done — side by side, not one at a time. On a nearly full
        // drive that was most of the run, and it went at the speed of one
        // transfer. It is safe in parallel because a claim that removes an
        // old build is one step that either succeeds whole or touches
        // nothing. Passes repeat while each still lands something.
        var pending = noRoom
        while !pending.isEmpty, !cancelled {
            let pass = await fetchEach(pending, into: folder, reclaiming: index,
                                       concurrently: limit, report: report, log: log)
            landed += pass.landed
            guard !pass.landed.isEmpty else { break }
            pending = pass.noRoom + pass.again
        }
        // Anything wanted that did not arrive, and whose devices now have no
        // image here at all, is said plainly — the one outcome worse than a
        // missing update is a missing device.
        let present = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter { $0.hasSuffix(".ipsw") })
        let landedNames = Set(landed.map(\.filename))
        for firmware in wanted where !landedNames.contains(firmware.filename) && !present.contains(firmware.filename) {
            // By what the catalog says each file is for, not by its name:
            // iPhone_4.7_P3_16.7.16 names no device at all.
            let covered = present.contains { name in
                !Set(firmware.devices).isDisjoint(with: Supersession.devices(of: name, using: index ?? DeviceIndex()))
            }
            if !covered {
                await log(LogEntry(kind: .bad, message: String(format: String(localized: "%1$@ has no image on the drive now: %2$@ did not arrive."),
                                                               firmware.name, firmware.filename)))
            }
        }
        // Swept whether or not the run is pruning: this is not someone else's
        // file being tidied away, it is this app's own unfinished business.
        if !cancelled {
            // A run that is not pruning has not read the catalog's whole
            // history, and the sweep needs it to measure what it finds.
            var known = index
            if known == nil { known = try? await deviceIndex(platform) }
            await removeFailedRemnants(in: folder, keeping: wanted,
                                       using: known ?? DeviceIndex(), log: log)
        }
        if prune, !cancelled {
            // What each image on the drive is for, so a build is replaced by
            // devices rather than by the name Apple happened to give the file.
            // Against what actually arrived, not what was meant to. A device
            // whose new build did not fit kept its old one only until here,
            // where the plan said the new one covered it — and it was left
            // with neither.
            await removeReplacedBuilds(in: folder, keeping: landed, using: index ?? DeviceIndex(), log: log)
        }
    }

    /// One pass at a list of files, returning the ones the line dropped.
    ///
    /// The cap here is not the download limit — the gate is. It is a few more
    /// than that, so a file that has finished downloading can be hashed while
    /// the slot it gave up is already carrying the next one.
    private func fetchEach(
        _ firmwares: [Firmware],
        into folder: URL,
        reclaiming index: DeviceIndex?,
        concurrently limit: Int,
        report: @escaping @Sendable @MainActor (Transfer) -> Void,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async -> (landed: [Firmware], noRoom: [Firmware], again: [Firmware]) {
        var pending = firmwares[...]
        var landed: [Firmware] = [], noRoom: [Firmware] = [], again: [Firmware] = []
        let atOnce = max(1, limit) + 4
        func sort(_ result: (Firmware, Outcome)?) {
            guard let (firmware, outcome) = result else { return }
            switch outcome {
            case .landed: landed.append(firmware)
            case .noRoom: noRoom.append(firmware)
            case .worthAnotherGo: again.append(firmware)
            case .settled: break
            }
        }
        await withTaskGroup(of: (Firmware, Outcome).self) { group in
            var running = 0
            while !cancelled, let firmware = pending.first {
                pending = pending.dropFirst()
                group.addTask { [self] in
                    (firmware, await fetch(firmware, into: folder, reclaiming: index,
                                           report: report, log: log))
                }
                running += 1
                if running >= atOnce {
                    sort(await group.next())
                    running -= 1
                }
            }
            for await result in group { sort(result) }
        }
        // Whatever never started is not a failure; it is a Stop.
        return (landed, cancelled ? [] : noRoom, cancelled ? [] : again)
    }

    /// What each model-named image has covered before, for reading a page that
    /// names images after models and gives their identifiers nowhere.
    func deviceIndex(_ platform: Platform) async throws -> DeviceIndex {
        var index = DeviceIndex()
        for channel in Channel.allCases {
            guard let releases = try? await catalog.everyBuild(platform, channel: channel).releases else { continue }
            for release in releases {
                for firmware in release.firmwares {
                    index.add(firmware, at: release.releasedAt)
                }
            }
        }
        return index
    }

    func everyBuild(_ platform: Platform, channel: Channel) async throws -> [Release] {
        let releases = try await catalog.everyBuild(platform, channel: channel).releases
        // The beta track carries the build that eventually shipped as well as
        // the ones leading up to it. Asked for betas and release candidates,
        // that is what comes back — a build Apple gave no beta or RC label is
        // a release, and belongs in the other channel.
        guard channel == .beta else { return releases }
        return releases.filter { $0.prerelease != nil }
    }

    /// Fetch exactly what was asked for, leaving everything else alone.
    func fetchChosen(
        _ firmwares: [Firmware],
        into folder: URL,
        concurrently limit: Int,
        report: @escaping @Sendable @MainActor (Transfer) -> Void,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async {
        resetCancellation()
        do { try checkVolume(folder) } catch {
            await log(LogEntry(kind: .bad, message: error.localizedDescription))
            return
        }
        await downloads.setLimit(limit)
        var remaining = firmwares
        for round in 1...3 {
            remaining = await fetchEach(remaining, into: folder, reclaiming: nil,
                                        concurrently: limit, report: report, log: log).again
            guard !remaining.isEmpty, !cancelled, round < 3 else { break }
            try? await Task.sleep(for: .seconds(Double(round) * 20))
        }
    }

    /// `nil` means every device; an empty set means none. They used to be the
    /// same value, so clearing the device list fetched the whole catalog.
    /// The newest signed release for each image, for the device list to say
    /// what each device would be kept at.
    func latestReleases(_ platform: Platform) async throws -> [Release] {
        try await catalog.latest(platform).releases
    }

    func wantedFirmwares(_ platform: Platform, devices: Set<String>?) async throws -> [Firmware] {
        let document = try await catalog.latest(platform)
        return document.releases.flatMap(\.firmwares).filter { firmware in
            guard firmware.mightBeSigned else { return false }
            guard let devices else { return true }
            return !devices.isDisjoint(with: firmware.devices)
        }
    }

    /// An unmounted drive would otherwise be recreated as an empty folder on the
    /// boot disk and quietly filled with what belongs on the external one.
    func checkVolume(_ folder: URL) throws {
        let parts = folder.path(percentEncoded: false).split(separator: "/", omittingEmptySubsequences: true)
        guard parts.first == "Volumes", parts.count > 1 else { return }
        let volume = "/Volumes/\(parts[1])"
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
        // These come back as directories, so they carry a trailing slash that the
        // path being checked does not. Comparing the two as they arrive called
        // every drive unmounted, mounted or not.
        guard mounted.contains(where: { trimmed($0.standardizedFileURL) == volume }) else {
            throw SyncError.volumeNotMounted(volume)
        }
    }

    private func trimmed(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// What the catalog knows about which devices an image covers, for filling in
/// what Apple's downloads page leaves out.
///
/// Not a union across every build: a model-named image drops devices as they
/// stop being supported — iPad_Pro_A12X_A12Z covered four iPads by iPadOS 27
/// and twelve before that — so unioning would offer a build to a device it
/// cannot restore. The newest build that used a name is what that name means.
struct DeviceIndex: Sendable {
    /// The same image in the catalog, which settles it exactly.
    private var byFilename: [String: [String]] = [:]
    /// Failing that, what the name covered in the newest build that used it.
    private var byModel: [String: (devices: [String], at: Date)] = [:]
    /// iPhone18,5 → "iPhone 17 Pro", for the sources that publish only the one.
    private(set) var names: [String: String] = [:]
    /// Where each file came from, so one left on the drive can be measured
    /// against the length Apple says it should be.
    private var links: [String: URL] = [:]

    mutating func add(_ firmware: Firmware, at moment: Date?) {
        guard !firmware.devices.isEmpty else { return }
        byFilename[firmware.filename] = firmware.devices
        links[firmware.filename] = firmware.url
        // Only an image for a single device says what that device is called;
        // one covering four carries all four names at once.
        if firmware.devices.count == 1 { names[firmware.devices[0]] = firmware.name }
        let when = moment ?? .distantPast
        if let held = byModel[firmware.modelKey], held.at >= when { return }
        byModel[firmware.modelKey] = (firmware.devices, when)
    }

    /// Take the newer of two, name by name, rather than merging their devices.
    mutating func formUnion(_ other: DeviceIndex) {
        names.merge(other.names) { mine, _ in mine }
        byFilename.merge(other.byFilename) { _, new in new }
        links.merge(other.links) { mine, _ in mine }
        byModel.merge(other.byModel) { mine, theirs in mine.at >= theirs.at ? mine : theirs }
    }

    func devices(for filename: String) -> [String] {
        exact(filename) ?? byModel[Firmware.modelKey(of: filename)]?.devices ?? []
    }

    /// The catalog's own answer for this very file, where it has one.
    func exact(_ filename: String) -> [String]? { byFilename[filename] }

    /// Where a file by this name is published, if the catalog knows it at all.
    func link(for filename: String) -> URL? { links[filename] }
}


/// A boolean two threads may look at.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return held }
    func set(_ newValue: Bool) { lock.lock(); held = newValue; lock.unlock() }
}
