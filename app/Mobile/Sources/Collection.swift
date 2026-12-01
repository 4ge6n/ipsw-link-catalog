import CryptoKit
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One device someone keeps, or wants to.
///
/// A model is not a device: a collector has three iPhone 4s, one on 4.3.3 and
/// two on 7.1.2, each with its own serial and its own scratches. So the entry
/// is the thing in the drawer, and the identifier says which model it is.
struct OwnedDevice: Codable, Identifiable, Hashable {
    struct Field: Codable, Identifiable, Hashable {
        var id = UUID()
        var name = ""
        var value = ""
    }

    var id = UUID()
    /// iPhone3,1
    var identifier: String
    var nickname = ""
    var group = ""
    /// The build installed, which is what the catalog is keyed by.
    var installedBuild = ""
    /// Its version as it was when recorded, so a build the catalog no longer
    /// lists, or one typed in by hand, still says what it was.
    var installedVersion = ""
    var serial = ""
    var color = ""
    var notes = ""
    var fields: [Field] = []
    /// Not owned yet: the next find.
    var wishlist = false
    var added = Date()
    /// When this entry was last changed, on whichever device changed it. Two
    /// copies of one entry are settled by it: the newer edit is kept.
    var modified = OwnedDevice.now

    init(identifier: String, wishlist: Bool = false) {
        self.identifier = identifier
        self.wishlist = wishlist
    }

    /// Now, to the millisecond, which is as finely as the date is written
    /// down. Anything finer would be lost on the way to disk and back, and
    /// the copy read back would no longer match the copy in memory.
    static var now: Date { Date().toMillisecond }

    /// Every key but the identifier is optional, so a backup made by an
    /// earlier version, or by hand, still reads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try c.decode(String.self, forKey: .identifier)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        installedBuild = try c.decodeIfPresent(String.self, forKey: .installedBuild) ?? ""
        installedVersion = try c.decodeIfPresent(String.self, forKey: .installedVersion) ?? ""
        serial = try c.decodeIfPresent(String.self, forKey: .serial) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        fields = try c.decodeIfPresent([Field].self, forKey: .fields) ?? []
        wishlist = try c.decodeIfPresent(Bool.self, forKey: .wishlist) ?? false
        added = try c.decodeIfPresent(Date.self, forKey: .added) ?? Date()
        modified = try c.decodeIfPresent(Date.self, forKey: .modified) ?? added
    }

    var name: String { DeviceNames.name(identifier) }
    var title: String { nickname.isEmpty ? name : nickname }

    /// 7 for "7.1.2", for the coverage screen.
    var installedMajor: Int? {
        wishlist ? nil : installedVersion.split(separator: ".").first.flatMap { Int($0) }
    }

    /// Whether this runs iOS or iPadOS, the two the coverage screen counts.
    var isHandheld: Bool {
        identifier.hasPrefix("iPhone") || identifier.hasPrefix("iPad") || identifier.hasPrefix("iPod")
    }

    func matches(_ search: String) -> Bool {
        [identifier, name, nickname, group, serial, color, notes, installedVersion, installedBuild]
            .contains { $0.localizedCaseInsensitiveContains(search) }
        || fields.contains { $0.value.localizedCaseInsensitiveContains(search) }
    }
}

/// The devices kept, and the ones wanted. Held on the device, in Application
/// Support rather than Documents, so the Files app — which shows Documents as
/// the place saved images go — never shows it as one of them.
///
/// With iCloud on, a copy also goes to the person's iCloud key-value store,
/// and each iPhone and iPad signed in to it folds what it finds there into
/// its own. The file here stays the collection: iCloud is only ever merged
/// in, never read in place of it, so turning sync off, signing out, or never
/// having an account loses nothing.
@MainActor
@Observable
final class DeviceCollection {
    static let shared = DeviceCollection()

    private(set) var devices: [OwnedDevice] = []
    private(set) var failure: String?
    /// Why the last copy did not reach iCloud, if it did not.
    private(set) var syncFailure: String?

    /// Stored and written through, for the reason Notifications gives.
    var syncsWithiCloud: Bool {
        didSet {
            guard syncsWithiCloud != oldValue else { return }
            UserDefaults.standard.set(syncsWithiCloud, forKey: "collectionSyncsWithiCloud")
            syncFailure = nil
            if syncsWithiCloud {
                cloud.synchronize()
                pull()
            }
        }
    }

    /// Entries deleted here or on another device, and when. A deletion has
    /// to be remembered, or the next device to merge would hand the entry
    /// straight back.
    /// Keyed by the entry's UUID as text, so it is written in a settled order.
    private var removed: [String: Date] = [:]

    private let location: URL = {
        let folder = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "collection.json")
    }()

    private var removedLocation: URL {
        location.deletingLastPathComponent().appending(path: "collection-removed.json")
    }

    private let cloud = NSUbiquitousKeyValueStore.default
    private static let cloudKey = "collection"

    private init() {
        syncsWithiCloud = UserDefaults.standard.object(forKey: "collectionSyncsWithiCloud") as? Bool ?? true
        if let data = try? Data(contentsOf: removedLocation),
           let read = try? Self.decoder.decode([String: Date].self, from: data) {
            removed = read
        }
        if let data = try? Data(contentsOf: location) {
            do { devices = try Self.decoder.decode([OwnedDevice].self, from: data) }
            catch {
                // Kept aside rather than written over: a file this version
                // cannot read is still somebody's collection.
                let aside = location.deletingLastPathComponent().appending(path: "collection-unreadable.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.copyItem(at: location, to: aside)
                failure = error.localizedDescription
                DiagnosticJournal.shared.record("error", area: "collection", event: "load",
                                                "Could not read the collection: \(error.localizedDescription)")
            }
        } else if let starred = UserDefaults.standard.stringArray(forKey: "favoriteDevices") {
            // The first tab used to be a list of starred models. Each becomes
            // a device in the collection, with nothing recorded about it yet.
            // The entry's identity comes from the model, so an iPhone and an
            // iPad that both had it starred bring one entry to iCloud, not two.
            devices = starred.map { identifier in
                var device = OwnedDevice(identifier: identifier)
                device.id = Self.id(starred: identifier)
                return device
            }
            save()
        }

        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud, queue: .main
        ) { [weak self] note in
            let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
            MainActor.assumeIsolated {
                if reason == NSUbiquitousKeyValueStoreQuotaViolationChange {
                    self?.syncFailure = String(localized: "The collection is too large for iCloud. It is still kept in full on this device.")
                } else {
                    self?.pull()
                }
            }
        }
        // Asks for whatever iCloud has that this device has not seen. What it
        // brings arrives as an external change; what is already held locally
        // is merged now.
        if syncsWithiCloud { cloud.synchronize() }
        pull()
    }

    /// The same UUID for the same starred model on every device.
    private static func id(starred identifier: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("starred:\(identifier)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    var owned: [OwnedDevice] { devices.filter { !$0.wishlist } }
    var wished: [OwnedDevice] { devices.filter(\.wishlist) }

    /// The groups in use, in the order they were first used.
    var groups: [String] {
        var seen = Set<String>()
        return owned.map(\.group).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func contains(_ identifier: String) -> Bool { devices.contains { $0.identifier == identifier } }

    func device(_ id: OwnedDevice.ID) -> OwnedDevice? { devices.first { $0.id == id } }

    @discardableResult
    func add(_ device: OwnedDevice) -> OwnedDevice.ID {
        var device = device
        device.modified = OwnedDevice.now
        devices.append(device)
        save()
        return device.id
    }

    func update(_ device: OwnedDevice) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return }
        var device = device
        device.modified = devices[index].modified
        // A form writes back on every redraw, not only on a change; only a
        // real change counts as an edit, or merely looking would win a merge.
        guard device != devices[index] else { return }
        device.modified = OwnedDevice.now
        devices[index] = device
        save()
    }

    func remove(_ id: OwnedDevice.ID) {
        devices.removeAll { $0.id == id }
        removed[id.uuidString] = OwnedDevice.now
        save()
    }

    /// Bound straight to the store, so a form edits the device itself.
    func binding(for id: OwnedDevice.ID) -> Binding<OwnedDevice>? {
        guard let device = device(id) else { return nil }
        return Binding(get: { [weak self] in self?.device(id) ?? device },
                       set: { [weak self] in self?.update($0) })
    }

    // MARK: Backup

    struct Backup: Codable {
        var format = 1
        var exported = Date()
        var devices: [OwnedDevice]
    }

    func backup() throws -> Data {
        try Self.encoder.encode(Backup(devices: devices))
    }

    /// Adds what the backup holds. A device already here — the same entry,
    /// read back — is replaced by the backup's copy; nothing else is removed.
    /// Restoring is an edit made now, so the restored copies are what the
    /// other devices take, and an entry deleted since comes back.
    @discardableResult
    func restore(from data: Data) throws -> Int {
        let backup = try Self.decoder.decode(Backup.self, from: data)
        let now = OwnedDevice.now
        for var device in backup.devices {
            device.modified = now
            removed[device.id.uuidString] = nil
            if let index = devices.firstIndex(where: { $0.id == device.id }) {
                devices[index] = device
            } else {
                devices.append(device)
            }
        }
        save()
        DiagnosticJournal.shared.record("info", area: "collection", event: "restore",
                                        "Restored \(backup.devices.count) devices from a backup")
        return backup.devices.count
    }

    /// A plain list, to paste somewhere.
    func text() -> String {
        func lines(_ device: OwnedDevice) -> [String] {
            var out = ["• " + device.title + (device.nickname.isEmpty ? "" : " (\(device.name))")]
            var detail = [device.identifier]
            if !device.installedVersion.isEmpty {
                detail.append(device.installedBuild.isEmpty ? device.installedVersion
                              : "\(device.installedVersion) (\(device.installedBuild))")
            }
            if !device.color.isEmpty { detail.append(device.color) }
            if !device.serial.isEmpty { detail.append(device.serial) }
            out.append("  " + detail.joined(separator: " · "))
            for field in device.fields where !field.name.isEmpty || !field.value.isEmpty {
                out.append("  \(field.name): \(field.value)")
            }
            if !device.notes.isEmpty { out.append("  " + device.notes.replacingOccurrences(of: "\n", with: "\n  ")) }
            return out
        }
        var out: [String] = []
        let ungrouped = owned.filter { $0.group.isEmpty }
        for group in groups {
            out.append(group)
            out += owned.filter { $0.group == group }.flatMap(lines)
            out.append("")
        }
        if !ungrouped.isEmpty {
            if !groups.isEmpty { out.append(String(localized: "Other devices")) }
            out += ungrouped.flatMap(lines)
            out.append("")
        }
        if !wished.isEmpty {
            out.append(String(localized: "Wishlist"))
            out += wished.flatMap(lines)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save(push: Bool = true) {
        do {
            try Self.encoder.encode(devices).write(to: location, options: .atomic)
            try Self.encoder.encode(removed).write(to: removedLocation, options: .atomic)
            failure = nil
        } catch {
            failure = error.localizedDescription
            DiagnosticJournal.shared.record("error", area: "collection", event: "save",
                                            "Could not save the collection: \(error.localizedDescription)")
        }
        if push { self.push() }
    }

    // MARK: iCloud

    /// What goes to iCloud: the whole collection under one key, compressed.
    /// The store holds a megabyte, which compressed is some thousands of
    /// entries; one key keeps a copy from ever arriving half-written.
    struct Snapshot: Codable, Equatable {
        var format = 1
        var devices: [OwnedDevice]
        var removed: [String: Date]

        init(devices: [OwnedDevice], removed: [String: Date]) {
            self.devices = devices
            self.removed = removed
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
            devices = try c.decodeIfPresent([OwnedDevice].self, forKey: .devices) ?? []
            removed = try c.decodeIfPresent([String: Date].self, forKey: .removed) ?? [:]
        }

        /// Equal when they would be written the same. A date read back is not
        /// always the same double as the one written, to the last bit, and
        /// two devices that disagreed about that would hand the same
        /// collection back and forth for ever.
        static func == (a: Snapshot, b: Snapshot) -> Bool { a.encoded == b.encoded }

        var encoded: Data? { try? DeviceCollection.cloudEncoder.encode(self) }

        /// Two copies of the collection made into one, the same one whichever
        /// device does it and in whichever order. Each entry is the newer of
        /// its two copies; an entry is gone if it was deleted after its last
        /// edit, and back if it was edited after.
        static func merge(_ local: Snapshot, _ remote: Snapshot) -> Snapshot {
            var removed = local.removed.merging(remote.removed, uniquingKeysWith: max)
            // A deletion only has to outlive the devices that might still hold
            // the entry. Forgotten after a year, the worst a long-unopened
            // device can do is bring an entry back, never lose one.
            let horizon = Date().addingTimeInterval(-365 * 24 * 3600)
            removed = removed.filter { $0.value > horizon }

            var newest: [UUID: OwnedDevice] = [:]
            for device in local.devices + remote.devices {
                guard let other = newest[device.id] else { newest[device.id] = device; continue }
                if newer(device, than: other) { newest[device.id] = device }
            }
            let devices = newest.values
                .filter { device in removed[device.id.uuidString].map { device.modified.milliseconds > $0.milliseconds } ?? true }
                .sorted { ($0.added.toMillisecond, $0.id.uuidString) < ($1.added.toMillisecond, $1.id.uuidString) }
            for device in devices { removed[device.id.uuidString] = nil }
            return Snapshot(devices: devices, removed: removed)
        }

        /// The later edit, and on the same millisecond the one whose contents
        /// sort later, so two devices settle a tie the same way.
        private static func newer(_ a: OwnedDevice, than b: OwnedDevice) -> Bool {
            if a.modified.milliseconds != b.modified.milliseconds {
                return a.modified.milliseconds > b.modified.milliseconds
            }
            let ea = (try? DeviceCollection.cloudEncoder.encode(a)) ?? Data()
            let eb = (try? DeviceCollection.cloudEncoder.encode(b)) ?? Data()
            return ea.lexicographicallyPrecedes(eb) == false && ea != eb
        }
    }

    private var snapshot: Snapshot { Snapshot(devices: devices, removed: removed) }

    /// What iCloud holds. Nil when it holds nothing, or nothing this version
    /// can read; a copy that cannot be read is left alone rather than
    /// written over, since it may be a newer version's.
    private func remote() -> (snapshot: Snapshot?, unreadable: Bool) {
        guard let stored = cloud.data(forKey: Self.cloudKey) else { return (nil, false) }
        do {
            let data = try (stored as NSData).decompressed(using: .lzfse) as Data
            let snapshot = try Self.decoder.decode(Snapshot.self, from: data)
            guard snapshot.format <= 1 else { throw CocoaError(.coderReadCorrupt) }
            return (snapshot, false)
        } catch {
            syncFailure = String(localized: "The copy in iCloud could not be read. The collection on this device is unchanged.")
            DiagnosticJournal.shared.record("error", area: "collection", event: "icloud",
                                            "Could not read the collection in iCloud: \(error.localizedDescription)")
            return (nil, true)
        }
    }

    /// Folds iCloud's copy into this one, and sends back the result if it
    /// differs from what iCloud has.
    private func pull() {
        guard syncsWithiCloud else { return }
        let (theirs, unreadable) = remote()
        guard !unreadable else { return }
        let merged = theirs.map { Snapshot.merge(snapshot, $0) } ?? snapshot
        if merged != snapshot {
            let before = devices.count
            devices = merged.devices
            removed = merged.removed
            save(push: false)
            DiagnosticJournal.shared.record("info", area: "collection", event: "icloud",
                                            "Merged the collection from iCloud: \(before) → \(devices.count) devices")
        }
        if merged != theirs { write(merged) }
    }

    /// Sends this device's copy, merged with iCloud's so that nothing another
    /// device sent since the last pull is overwritten.
    private func push() {
        guard syncsWithiCloud else { return }
        let (theirs, unreadable) = remote()
        guard !unreadable else { return }
        guard let theirs else { write(snapshot); return }
        let merged = Snapshot.merge(snapshot, theirs)
        if merged != snapshot {
            devices = merged.devices
            removed = merged.removed
            save(push: false)
        }
        if merged != theirs { write(merged) }
    }

    private func write(_ snapshot: Snapshot) {
        do {
            let json = try Self.cloudEncoder.encode(snapshot)
            let data = try (json as NSData).compressed(using: .lzfse) as Data
            // The store's limit for one value, less a margin for the key.
            guard data.count < 1_000_000 else {
                syncFailure = String(localized: "The collection is too large for iCloud. It is still kept in full on this device.")
                return
            }
            cloud.set(data, forKey: Self.cloudKey)
            syncFailure = nil
        } catch {
            syncFailure = error.localizedDescription
        }
    }

    // MARK: Coding

    /// Dates to the millisecond, so an edit made a moment after another on a
    /// different device is still the later one: 2026-10-19T08:30:00.125Z.
    /// The milliseconds are written out by hand rather than by a formatter,
    /// which may truncate .125 read back as .12499… to .124, so a date
    /// written, read and written again comes out the same.
    nonisolated private static func encodeDate(_ date: Date, _ encoder: Encoder) throws {
        let ms = date.milliseconds
        let fraction = ((ms % 1000) + 1000) % 1000
        let whole = Date(timeIntervalSince1970: TimeInterval((ms - fraction) / 1000))
        var c = encoder.singleValueContainer()
        try c.encode(whole.formatted(.iso8601).dropLast() + String(format: ".%03lldZ", fraction))
    }

    /// Read back with or without the fraction, so a backup written to the
    /// second, by an earlier version or by hand, still reads.
    nonisolated private static func decodeDate(_ decoder: Decoder) throws -> Date {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        var base = text
        var fraction: Int64 = 0
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix(while: \.isNumber)
            fraction = Int64(String((digits + "000").prefix(3))) ?? 0
            base = String(text[..<dot]) + text[digits.endIndex...]
        }
        guard let date = try? Date(base, strategy: .iso8601) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Not an ISO 8601 date: \(text)")
        }
        return Date(milliseconds: date.milliseconds + fraction)
    }

    nonisolated private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { try encodeDate($0, $1) }
        return encoder
    }()

    /// The same, without the spaces: it is counted against iCloud's megabyte.
    nonisolated fileprivate static let cloudEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { try encodeDate($0, $1) }
        return encoder
    }()

    nonisolated private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try decodeDate($0) }
        return decoder
    }()
}

extension Date {
    fileprivate init(milliseconds: Int64) {
        self.init(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
    }

    fileprivate var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }

    /// As it will be once written down and read back.
    var toMillisecond: Date { Date(milliseconds: milliseconds) }
}

/// The backup, as a file a share sheet can hand on.
struct CollectionBackupFile: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("IPSW Browser Collection.json")
    }
}

extension ReleaseFeed {
    /// Every build the catalog has for one device, betas included whatever
    /// the timeline is set to show, newest first. What is installed may well
    /// be a beta.
    func everyBuild(of identifier: String) -> [DeviceBuild] {
        var seen = Set<String>()
        var builds: [DeviceBuild] = []
        for entry in entries {
            for firmware in entry.release.firmwares where firmware.devices.contains(identifier) {
                guard seen.insert(entry.release.build).inserted else { continue }
                builds.append(DeviceBuild(entry: entry, firmware: firmware))
            }
        }
        return builds.sorted { Release.newestFirst($0.entry.release, $1.entry.release) }
    }

    /// What a device could move to from what it has: the newest signed
    /// release and the newest signed beta, each only if it is newer.
    func updates(for device: OwnedDevice) -> (release: DeviceBuild?, beta: DeviceBuild?) {
        let builds = everyBuild(of: device.identifier)
        let installed = builds.first { $0.entry.release.build.caseInsensitiveCompare(device.installedBuild) == .orderedSame }
        func newer(_ channel: Channel) -> DeviceBuild? {
            guard let newest = builds.first(where: { $0.entry.channel == channel && $0.firmware.signed == true }) else { return nil }
            guard let installed else { return device.installedBuild.isEmpty ? nil : newest }
            return Release.newestFirst(newest.entry.release, installed.entry.release) ? newest : nil
        }
        return (newer(.release), newer(.beta))
    }

    /// The major versions of iOS and iPadOS the catalog holds, newest first.
    var handheldMajors: [Int] {
        let majors = entries
            .filter { ($0.platform == .ios || $0.platform == .ipados) && $0.channel == .release }
            .compactMap(\.release.major)
        return Set(majors).sorted(by: >)
    }
}

extension Release {
    /// 7 for "7.1.2".
    var major: Int? { version.split(separator: ".").first.flatMap { Int($0) } }
}
