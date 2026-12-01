import CryptoKit
import Foundation

extension SyncEngine {
    /// Download one file if the folder does not already hold it intact.
    /// What came of one attempt at one file.
    enum Outcome: Sendable, Equatable {
        /// On the drive and matching Apple's checksum, whether it arrived
        /// now or was already there.
        case landed
        /// Did not fit while other transfers were writing. Worth one more
        /// go once they have finished, when the only room in question is
        /// its own predecessor's.
        case noRoom
        /// The line gave out. Worth another go in a moment.
        case worthAnotherGo
        /// Not worth asking again this run: stopped, or Apple's own copy
        /// does not match Apple's own checksum.
        case settled
    }

    @discardableResult
    nonisolated func fetch(
        _ firmware: Firmware,
        into folder: URL,
        /// What the run will delete once this one is here, so the room it is
        /// about to give back counts as room. Nothing is reclaimed when the
        /// run is not pruning, because then nothing is deleted.
        reclaiming index: DeviceIndex? = nil,
        report: @escaping @Sendable @MainActor (Transfer) -> Void,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async -> Outcome {
        let destination = folder.appending(path: firmware.filename)
        // Written under another name until it is whole and checked. A file
        // with the image's own name is then always a finished one — ours, or
        // one Finder put there when it restored something — and anything
        // unfinished is unmistakably this app's, to resume or to clear away.
        let part = folder.appending(path: firmware.filename + ".part")
        var transfer = Transfer(id: firmware.id, name: firmware.filename, device: firmware.name)
        transfer.state = .checking
        await report(transfer)

        if await isIntact(destination, sha1: firmware.sha1) {
            transfer.state = .done(alreadyHad: true)
            await report(transfer)
            await log(LogEntry(kind: .detail, message: String(format: String(localized: "Already have %@"), firmware.filename)))
            return .landed
        }
        do {
            let expected = try await contentLength(firmware.url)
            let onDisk = fileSize(destination)
            // Apple publishes no checksum for some older images, and without one
            // the length is the only thing there is to go on. Treating that as a
            // failed check threw the file away and fetched it again on every run,
            // which could never learn anything the run before had not.
            if firmware.sha1 == nil, let size = onDisk, expected > 0, size == expected {
                transfer.total = expected
                transfer.received = size
                transfer.state = .done(alreadyHad: true)
                await report(transfer)
                await log(LogEntry(kind: .detail, message: String(format: String(localized: "Already have %@"), firmware.filename)))
                return .landed
            }
            if let size = onDisk {
                if isBeingWritten(destination) {
                    // Finder restores from this folder, and downloads into it
                    // when the image it wants is not there. A file with the
                    // right name that is still growing is that, and is left
                    // to finish; the next run finds it whole and checks it.
                    // Not a failure, and not reported as one: nothing is
                    // wrong, and a red row or a "some files failed"
                    // notification about Finder doing its job would be.
                    transfer.state = .skipped(String(localized: "Finder is writing it"))
                    await report(transfer)
                    await log(LogEntry(kind: .info, message: String(format: String(localized: "%@ is still being written by another app; left alone until it is finished"), firmware.filename)))
                    return .settled
                }
                if expected > 0, size < expected, fileSize(part) == nil {
                    // Earlier versions wrote in place. What they left is the
                    // start of this file, and it is carried on from, not thrown
                    // away.
                    try? FileManager.default.moveItem(at: destination, to: part)
                } else {
                    // Full length but the wrong bytes: damaged, not partial,
                    // and resuming would only append to the damage.
                    try? FileManager.default.removeItem(at: destination)
                    VerifiedStore.shared.forget(destination)
                    await log(LogEntry(kind: .warning, message: String(format: String(localized: "Refetching %@: the copy on disk did not match"), firmware.filename)))
                }
            }
            // A part longer than the file it is part of is not a start of it.
            if let size = fileSize(part), expected > 0, size > expected {
                try? FileManager.default.removeItem(at: part)
            }
            transfer.total = expected
            // Asked before a byte is fetched. Without this the run filled the
            // drive: every device Apple still signs is some two hundred images,
            // and nothing was counting them against the room left.
            let reclaimable = index.map { reclaimableSpace(replacedBy: firmware, in: folder, using: $0) } ?? 0
            guard hasRoom(for: expected, in: folder, alreadyHave: (fileSize(part) ?? 0) + reclaimable) else {
                let free = freeSpace(at: folder) ?? 0
                transfer.state = .failed(String(localized: "not enough room"))
                await report(transfer)
                await log(LogEntry(kind: .bad, message: String(format: String(localized: "No room for %1$@: it needs %2$@ and %3$@ is free."),
                                                               firmware.filename,
                                                               ByteCountFormatter.string(fromByteCount: expected, countStyle: .file),
                                                               ByteCountFormatter.string(fromByteCount: free, countStyle: .file))))
                // Another go will find the same drive with the same room on it.
                return .noRoom
            }
            for attempt in 1...2 {
                transfer.resumedFrom = fileSize(part) ?? 0
                transfer.received = transfer.resumedFrom
                transfer.startedAt = .now
                // The queue is here, not around the whole of this: a file
                // waits for a place on the line, gives it up the moment the
                // last byte lands, and is hashed outside it.
                transfer.state = .queued
                await report(transfer)
                await downloads.enter()
                // Room is claimed, not just looked at. Six transfers used to
                // look at the same free space, each see enough for itself,
                // and start together — and the drive filled under all six at
                // once, leaving six part-files that each held room the others
                // needed. What a transfer is about to write is set aside for
                // it while it writes, and counted against everyone else.
                let needed = max(0, expected - (fileSize(part) ?? 0))
                // The builds this one replaces are going at the end of the run
                // anyway. When their room is what makes the difference, they
                // go now, and the room they leave is this transfer's: removed
                // and claimed in one step, so another transfer cannot take it
                // in between and leave this device with neither build.
                let replaced = index.map { replacedFiles(by: firmware, in: folder, using: $0) } ?? []
                let claim = await claimRoom(needed, in: folder, replacing: replaced)
                for name in claim.removed {
                    await log(LogEntry(kind: .info, message: String(format: String(localized: "Removed older build %1$@ first, to make room for %2$@"),
                                                                   name, firmware.filename)))
                }
                // Once the old build is gone, this download is the only image
                // the device has. A failure from here on is not given up on
                // this run: what arrived is kept and carried on from.
                let replacedOld = !claim.removed.isEmpty
                if replacedOld { await waitForRoom(needed, in: folder) }
                let roomHeld = claim.held
                guard roomHeld else {
                    await downloads.leave()
                    let free = freeSpace(at: folder) ?? 0
                    transfer.state = .failed(String(localized: "not enough room"))
                    await report(transfer)
                    await log(LogEntry(kind: .bad, message: String(format: String(localized: "No room for %1$@: it needs %2$@ and %3$@ is free."),
                                                                   firmware.filename,
                                                                   ByteCountFormatter.string(fromByteCount: needed, countStyle: .file),
                                                                   ByteCountFormatter.string(fromByteCount: free, countStyle: .file))))
                    return .noRoom
                }
                transfer.state = .downloading
                transfer.startedAt = .now
                await report(transfer)
                do {
                    try await carryOn(firmware, to: part, from: &transfer, report: report, log: log)
                    await releaseRoom(needed, in: folder)
                    await downloads.leave()
                } catch {
                    await releaseRoom(needed, in: folder)
                    await downloads.leave()
                    // A drive that filled anyway — another program wrote to
                    // it — is not a line that dropped. The part-file cannot
                    // be finished and only holds room something else could
                    // use, and asking again in twenty seconds finds the same
                    // full drive.
                    if Self.isOutOfSpace(error), replacedOld {
                        // The old build is already gone, so throwing this away
                        // would leave the device with nothing. Keep it; the
                        // next pass carries on from it once others finish.
                        transfer.state = .failed(String(localized: "not enough room"))
                        await report(transfer)
                        await log(LogEntry(kind: .warning, message: String(format: String(localized: "The drive filled while %@ was arriving; kept to carry on from, since its old build is already gone."), firmware.filename)))
                        return .worthAnotherGo
                    }
                    if Self.isOutOfSpace(error) {
                        try? FileManager.default.removeItem(at: part)
                        transfer.state = .failed(String(localized: "not enough room"))
                        await report(transfer)
                        await log(LogEntry(kind: .bad, message: String(format: String(localized: "The drive filled while %@ was arriving; what arrived was removed."), firmware.filename)))
                        return .noRoom
                    }
                    throw error
                }
                transfer.state = .verifying
                await report(transfer)
                let whole: Bool
                if let sha1 = firmware.sha1 {
                    transfer.received = 0
                    transfer.resumedFrom = 0
                    transfer.startedAt = .now
                    await report(transfer)
                    let shown = transfer
                    whole = await isIntact(part, sha1: sha1) { bytes in
                        var now = shown
                        now.received = bytes
                        Task { @MainActor in report(now) }
                    }
                } else {
                    // No checksum to read it against: the length is all there is.
                    whole = expected <= 0 || fileSize(part) == expected
                }
                if !whole {
                    if attempt == 1 {
                        // A resumed transfer can inherit damage from what was there.
                        try? FileManager.default.removeItem(at: part)
                        VerifiedStore.shared.forget(part)
                        await log(LogEntry(kind: .warning, message: String(format: String(localized: "Checksum did not match; fetching %@ whole"), firmware.filename)))
                        continue
                    }
                    let quarantine = destination.appendingPathExtension("sha1-mismatch")
                    try? FileManager.default.removeItem(at: quarantine)
                    try? FileManager.default.moveItem(at: part, to: quarantine)
                    VerifiedStore.shared.forget(part)
                    throw SyncError.checksumMismatch(firmware.filename)
                }
                // Only now does it take the image's name.
                try await land(part, as: destination, sha1: firmware.sha1)
                break
            }
            transfer.state = .done(alreadyHad: false)
            await report(transfer)
            await log(LogEntry(kind: .good, message: String(format: String(localized: firmware.sha1 == nil ? "Downloaded %@" : "Downloaded %@, SHA-1 verified"), firmware.filename)))
            return .landed
        } catch is CancellationError {
            transfer.state = .skipped(String(localized: "stopped"))
            await report(transfer)
            await log(LogEntry(kind: .warning, message: String(format: String(localized: "Stopped %@; what arrived is kept to carry on from"), firmware.filename)))
            return .settled
        } catch {
            transfer.state = .failed(error.localizedDescription)
            await report(transfer)
            await log(LogEntry(kind: .bad, message: error.localizedDescription))
            // A checksum that will not match is Apple's copy against Apple's
            // own number, and asking again in thirty seconds cannot change it;
            // anything else is the line, which can.
            if case SyncError.checksumMismatch = error { return .settled }
            return .worthAnotherGo
        }
    }

    /// Fetch it, and pick it up again if the connection gives out.
    ///
    /// A twelve gigabyte transfer is minutes long, and a connection that
    /// drops once in those minutes used to end it: the whole file was marked
    /// failed and left for the next day's run. What has arrived is on disk
    /// already, so carrying on from it costs nothing — and a transfer that is
    /// still making progress is not one to give up on.
    nonisolated private func carryOn(
        _ firmware: Firmware,
        to destination: URL,
        from transfer: inout Transfer,
        report: @escaping @Sendable @MainActor (Transfer) -> Void,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async throws {
        var lastFailure: Error?
        for attempt in 1...4 {
            // The progress callback may run on any thread, so it reports a
            // copy of its own rather than writing to one shared with this loop;
            // what arrived is read back from the file instead.
            let held = transfer
            do {
                try await download(firmware.url, to: destination, from: held.resumedFrom) { received in
                    var now = held
                    now.received = received
                    Task { @MainActor in report(now) }
                }
                transfer.received = fileSize(destination) ?? transfer.received
                return
            } catch is CancellationError {
                transfer.received = fileSize(destination) ?? transfer.received
                throw CancellationError()
            } catch {
                lastFailure = error
                let sofar = fileSize(destination) ?? 0
                // Nothing arrived this time either: the connection is not
                // coming back within this run.
                guard attempt < 4 else { break }
                await log(LogEntry(kind: .warning, message: String(format: String(localized: "%1$@ stopped at %2$@; carrying on from there"),
                                                                   firmware.filename,
                                                                   ByteCountFormatter.string(fromByteCount: sofar, countStyle: .file))))
                try? await Task.sleep(for: .seconds(Double(attempt) * 2))
                if await isCancelled { throw CancellationError() }
                transfer.resumedFrom = sofar
                transfer.received = sofar
                transfer.startedAt = .now
            }
        }
        throw lastFailure ?? SyncError.http(0, firmware.filename)
    }

    /// Append to whatever is already on disk rather than starting over.
    nonisolated private func download(_ url: URL, to destination: URL, from offset: Int64,
                          progress: @escaping @Sendable (Int64) -> Void) async throws {
        let receiver = Receiver(to: destination, from: offset,
                                progress: progress, shouldStop: stopRequested)
        try await receiver.receive(url, using: Self.transferConfiguration)
    }

    /// The same settings the rest of the app uses, minus the cache: a ten
    /// gigabyte image has nothing to gain from being remembered.
    nonisolated static var transferConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return configuration
    }

    nonisolated private func contentLength(_ url: URL) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        return response.expectedContentLength > 0 ? response.expectedContentLength : 0
    }

    /// How big the file is right now.
    ///
    /// Not through URL.resourceValues: a URL keeps the answers it has already
    /// been given, so a file this app had just deleted still reported its old
    /// size. The next download then asked for the bytes after the end of a
    /// file that was not there, got an empty answer, and wrote an empty file
    /// over the damaged one it was sent to replace.
    /// What the builds this one replaces are taking up. Once it is here they
    /// go, so what they hold is room this transfer may use — a drive with one
    /// old copy of everything has room for a new copy of everything.
    /// The files on the drive that this build replaces.
    nonisolated func replacedFiles(by firmware: Firmware, in folder: URL,
                                   using index: DeviceIndex) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return contents.filter {
            $0.pathExtension == "ipsw"
            && Supersession.isReplaced($0.lastPathComponent, by: [firmware], using: index)
        }
    }

    nonisolated func reclaimableSpace(replacedBy firmware: Firmware, in folder: URL,
                                      using index: DeviceIndex) -> Int64 {
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return contents
            .filter { $0.pathExtension == "ipsw" }
            .filter { Supersession.isReplaced($0.lastPathComponent, by: [firmware], using: index) }
            .compactMap { fileSize($0) }
            .reduce(0, +)
    }

    /// How much room is left where these are being kept.
    /// What can be written to the folder's drive right now.
    ///
    /// Asked of the file system each time. A URL keeps the answers it has
    /// been given, so the same folder asked twice reported the room it had
    /// the first time, however much had been written since. And it is the
    /// room actually free, not the "important usage" figure, which counts
    /// space the system could purge — a promise, on an external drive, that
    /// the write does not get to cash.
    nonisolated func freeSpace(at folder: URL) -> Int64? {
        var stats = statfs()
        guard statfs(folder.path(percentEncoded: false), &stats) == 0 else { return nil }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }

    /// Which drive a folder is on, so two folders on one drive share one
    /// account of what has been set aside.
    nonisolated func volume(of folder: URL) -> String {
        var stats = statfs()
        guard statfs(folder.path(percentEncoded: false), &stats) == 0 else {
            return folder.path(percentEncoded: false)
        }
        return withUnsafeBytes(of: stats.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// Whether an error is the drive being full, however it was phrased.
    nonisolated static func isOutOfSpace(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOSPC) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? Error { return isOutOfSpace(underlying) }
        return false
    }

    /// Whether one more image of this size can be taken without filling the
    /// drive. A little is always left: a volume with nothing free at all stops
    /// being a volume that anything — this app included — can work on.
    nonisolated func hasRoom(for bytes: Int64, in folder: URL, alreadyHave onDisk: Int64 = 0) -> Bool {
        // Nothing left to write needs no room. A finished download waiting
        // only for its name was refused for want of the margin, on the very
        // drive it was about to free, and never landed.
        guard bytes > 0, bytes - onDisk > 0, let free = freeSpace(at: folder) else { return true }
        return bytes - onDisk + Self.spareRoom <= free
    }

    /// Kept free whatever happens.
    nonisolated static let spareRoom: Int64 = 2 << 30

    nonisolated func fileSize(_ url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return (attributes?[.size] as? NSNumber)?.int64Value
    }

    /// Hashing hundreds of gigabytes on every run is not affordable, so a file
    /// whose size and modification date still match what was verified before is
    /// taken on trust; anything else is hashed.
    /// Read every image in a folder against Apple's own SHA-1 — not the record
    /// of having done so, but the bytes. A daily run trusts that record so it
    /// need not read a terabyte every night; this is for when you want to know
    /// rather than to be told.
    func verify(_ platform: Platform, in folder: URL,
                concurrently limit: Int = 3,
                report: @escaping @Sendable @MainActor (Transfer) -> Void,
                log: @escaping @Sendable @MainActor (LogEntry) -> Void) async throws {
        try checkVolume(folder)
        let known = try await everyBuild(platform, channel: .release)
            + everyBuild(platform, channel: .beta)
        var sums: [String: String] = [:]
        var names: [String: String] = [:]
        var covers: [String: [String]] = [:]
        for release in known {
            for firmware in release.firmwares {
                if let sha1 = firmware.sha1 { sums[firmware.filename] = sha1 }
                names[firmware.filename] = firmware.name
                covers[firmware.filename] = firmware.devices
            }
        }
        // Newest device first, and its newest build before its older ones.
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? [])
            .filter { $0.hasSuffix(".ipsw") }
            .sorted { Firmware.comesFirst($0, $1, devices: { covers[$0] ?? [] }) }
        guard !files.isEmpty else {
            await log(LogEntry(kind: .info, message: String(format: String(localized: "Nothing to check in %@"), folder.lastPathComponent)))
            return
        }
        // Everything in the queue before anything starts, so what is left is
        // always visible — it used to appear one file at a time, as it began.
        func transfer(_ name: String) -> Transfer {
            var t = Transfer(id: "verify-\(folder.path(percentEncoded: false))-\(name)", name: name,
                             device: names[name] ?? name)
            t.total = fileSize(folder.appending(path: name)) ?? 0
            return t
        }
        for name in files {
            var queued = transfer(name)
            queued.state = .queued
            await report(queued)
        }
        // A few at a time, not one: hashing is the disk and a core each, and
        // a Mac has several of both. Held by its own gate rather than the one
        // downloads use, so a check never waits behind a transfer.
        await hashing.setLimit(limit)
        struct Tally: Sendable { var good = 0, bad = 0, unknown = 0 }
        let tally = await withTaskGroup(of: Tally.self) { group in
            var total = Tally()
            func add(_ one: Tally) {
                total.good += one.good; total.bad += one.bad; total.unknown += one.unknown
            }
            // Started in the order above and no faster than they can be
            // hashed. Every file used to be started at once to wait at the
            // gate, and which was let through next was whichever task the
            // system happened to run first.
            var running = 0
            for name in files {
                if running >= max(1, limit), let one = await group.next() {
                    add(one)
                    running -= 1
                }
                running += 1
                group.addTask { [self] in
                    var result = Tally()
                    if await isCancelled { return result }
                    let file = folder.appending(path: name)
                    var current = transfer(name)
                    guard let sha1 = sums[name] else {
                        result.unknown = 1
                        current.state = .done(alreadyHad: true)
                        await report(current)
                        await log(LogEntry(kind: .warning, message: String(format: String(localized: "%@ — Apple publishes no checksum for this one"), name)))
                        return result
                    }
                    await hashing.enter()
                    current.state = .verifying
                    current.startedAt = .now
                    await report(current)
                    // Read the bytes rather than the note saying they were read.
                    VerifiedStore.shared.forget(file)
                    let shown = current
                    let matches = await isIntact(file, sha1: sha1) { bytes in
                        var now = shown
                        now.received = bytes
                        Task { @MainActor in report(now) }
                    }
                    // Said before the place is given up, not after: the next
                    // file takes it at once, and reporting in the other order
                    // put one more "checking" on screen than the limit allows.
                    if matches {
                        result.good = 1
                        current.received = current.total
                        current.state = .done(alreadyHad: true)
                        await report(current)
                    } else {
                        result.bad = 1
                        current.state = .failed(String(localized: "does not match"))
                        await report(current)
                        await log(LogEntry(kind: .bad, message: String(format: String(localized: "%@ does not match Apple's checksum."), name)))
                    }
                    await hashing.leave()
                    return result
                }
            }
            for await one in group { add(one) }
            return total
        }
        let (good, bad, unknown) = (tally.good, tally.bad, tally.unknown)
        await log(LogEntry(kind: bad == 0 ? .good : .bad,
                           message: String(format: String(localized: "Checked %1$lld: %2$lld matched, %3$lld did not, %4$lld had nothing to check against."),
                                           files.count, good, bad, unknown)))
    }

    nonisolated func isIntact(_ url: URL, sha1: String?,
                              progress: (@Sendable (Int64) -> Void)? = nil) async -> Bool {
        guard let sha1, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return false }
        if VerifiedStore.shared.matches(url, sha1: sha1) { return true }
        guard let digest = try? sha1OfFile(url, progress: progress), digest == sha1.lowercased() else { return false }
        VerifiedStore.shared.remember(url, sha1: sha1)
        return true
    }

    /// SHA-1 of a file, saying how far it has read as it goes. A twelve-
    /// gigabyte image takes a while, and a spinner for all of it said
    /// nothing about whether it was moving.
    nonisolated private func sha1OfFile(_ url: URL, progress: (@Sendable (Int64) -> Void)? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        var done = false
        var read: Int64 = 0
        var told: Int64 = 0
        while !done {
            // Each chunk comes back autoreleased, and nothing drains the pool
            // inside a loop of one's own making. Hashing a ten gigabyte image
            // therefore held all ten of them at once — and the daily run hashes
            // whatever is already on the drive, which is why this only showed
            // itself on a drive that already had something on it.
            try autoreleasepool {
                guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else {
                    done = true
                    return
                }
                hasher.update(data: chunk)
                read += Int64(chunk.count)
            }
            if let progress, read - told >= 64 << 20 {
                told = read
                progress(read)
            }
        }
        progress?(read)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Remove the build each newly present file replaces, and nothing else.
    /// Wait for the room a removal gave back to show up as free.
    ///
    /// APFS does not always hand back a deleted file's blocks at the moment of
    /// the delete. A transfer that removed its old build and started writing
    /// straight away could run into a full drive on room it had been counted
    /// as having — and by then the old build was gone.
    nonisolated func waitForRoom(_ bytes: Int64, in folder: URL) async {
        for _ in 0..<60 {
            if let free = freeSpace(at: folder), free >= bytes { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Give a finished, checked download the image's own name.
    nonisolated func land(_ part: URL, as destination: URL, sha1: String?) async throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
            // Something else finished the same image meanwhile — Finder does,
            // when it restores a device from this folder. Theirs is as good
            // as ours if it checks out.
            if await isIntact(destination, sha1: sha1) {
                try? manager.removeItem(at: part)
                VerifiedStore.shared.forget(part)
                return
            }
            try manager.removeItem(at: destination)
            VerifiedStore.shared.forget(destination)
        }
        do {
            try manager.moveItem(at: part, to: destination)
        } catch where Self.isOutOfSpace(error) {
            // Even a rename writes a little on APFS. On a drive at the brim it
            // can fail; the whole, checked part stays, and lands on a later
            // pass once something has given room back.
            throw SyncError.landingDeferred(destination.lastPathComponent)
        }
        VerifiedStore.shared.forget(part)
        if let sha1 { VerifiedStore.shared.remember(destination, sha1: sha1) }
    }

    /// Whether another app is writing this file now: changed in the last few
    /// minutes. Finder downloads into the folder it restores from.
    nonisolated func isBeingWritten(_ url: URL, within seconds: TimeInterval = 600) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
              let modified = attributes[.modificationDate] as? Date else { return false }
        return Date.now.timeIntervalSince(modified) < seconds
    }

    /// Clear away what a failed transfer left behind.
    ///
    /// A file that is not wanted is normally left alone — someone may have put
    /// it there on purpose, and this app does not tidy other people's drives.
    /// The exception is its own wreckage: a part-file from a device that was
    /// later unticked stayed for ever, counted against the room, and looked
    /// from the outside exactly like an image that was already there.
    ///
    /// Only a file the catalog can name and measure is touched, and only when
    /// it is short of the length Apple gives for it. A file of the right
    /// length is a real image, wanted or not, and is left where it is.
    nonisolated func removeFailedRemnants(
        in folder: URL,
        keeping wanted: [Firmware],
        using index: DeviceIndex,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async {
        let manager = FileManager.default
        let contents = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let keep = Set(wanted.map(\.filename))
        for file in contents {
            let name = file.lastPathComponent
            // A quarantined copy is damaged by definition: it was fetched
            // twice and hashed wrong both times.
            if file.pathExtension == "sha1-mismatch" {
                try? manager.removeItem(at: file)
                await log(LogEntry(kind: .info, message: String(format: String(localized: "Removed the damaged copy left behind by %@"), name)))
                continue
            }
            // Our own unfinished downloads: anything not wanted any more goes.
            // A wanted one stays, to be carried on from.
            if file.pathExtension == "part" {
                let image = String(name.dropLast(".part".count))
                guard !keep.contains(image) else { continue }
                try? manager.removeItem(at: file)
                VerifiedStore.shared.forget(file)
                await log(LogEntry(kind: .info, message: String(format: String(localized: "Removed an unfinished download of %@ that is no longer wanted"), image)))
                continue
            }
            // An image-named file that is short is either left over from
            // before downloads had their own name, or Finder still writing
            // one. Only the first is cleared, and only once nothing has
            // touched it for six hours.
            guard file.pathExtension == "ipsw", !keep.contains(name),
                  !isBeingWritten(file, within: 6 * 3600),
                  let link = index.link(for: name), let onDisk = fileSize(file),
                  let expected = try? await contentLength(link), expected > 0,
                  onDisk < expected
            else { continue }
            do {
                try manager.removeItem(at: file)
                VerifiedStore.shared.forget(file)
                await log(LogEntry(kind: .info, message: String(format: String(localized: "Removed an unfinished %1$@ (%2$@ of %3$@) that is no longer wanted"),
                                                               name,
                                                               ByteCountFormatter.string(fromByteCount: onDisk, countStyle: .file),
                                                               ByteCountFormatter.string(fromByteCount: expected, countStyle: .file))))
            } catch {
                await log(LogEntry(kind: .warning, message: String(format: String(localized: "Could not remove %1$@: %2$@"), name, error.localizedDescription)))
            }
        }
    }

    nonisolated func removeReplacedBuilds(
        in folder: URL,
        keeping wanted: [Firmware],
        using index: DeviceIndex,
        log: @escaping @Sendable @MainActor (LogEntry) -> Void
    ) async {
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in contents where file.pathExtension == "ipsw" {
            let name = file.lastPathComponent
            // Only a build whose every device has a newer one here is removed.
            guard Supersession.isReplaced(name, by: wanted, using: index) else { continue }
            do {
                try FileManager.default.removeItem(at: file)
                VerifiedStore.shared.forget(file)
                await log(LogEntry(kind: .info, message: String(format: String(localized: "Removed older build %@"), name)))
            } catch {
                await log(LogEntry(kind: .warning, message: String(format: String(localized: "Could not remove %1$@: %2$@"), name, error.localizedDescription)))
            }
        }
    }
}
