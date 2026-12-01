import SwiftUI
import UniformTypeIdentifiers

/// The first tab: this device, then every device kept and wanted, with what
/// each one runs and what it could move to.
struct MyDevicesView: View {
    @Environment(ReleaseFeed.self) private var feed
    @State private var collection = DeviceCollection.shared
    @State private var search = ""
    @State private var path = NavigationPath()
    @State private var adding = false
    @State private var importing = false
    @State private var restored: String?

    private struct Coverage: Hashable {}

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if search.isEmpty {
                    Section(String(format: String(localized: "This %@"), ThisDevice.current.kindName)) {
                        NavigationLink(value: ThisDevice.current.identifier) {
                            ThisDeviceSummary()
                        }
                        if !collection.contains(ThisDevice.current.identifier) {
                            Button(String(format: String(localized: "Add This %@ to the Collection"),
                                          ThisDevice.current.kindName), systemImage: "plus.circle") {
                                path.append(collection.add(.thisDevice()))
                            }
                        }
                    }
                    Section {
                        NavigationLink(value: Coverage()) {
                            LabeledContent {
                                let covered = coveredCount
                                if !feed.handheldMajors.isEmpty {
                                    Text("\(covered) / \(feed.handheldMajors.count)").monospacedDigit()
                                }
                            } label: {
                                Label("OS Coverage", systemImage: "square.grid.3x3.topleft.filled")
                            }
                        }
                    }
                }

                ForEach(sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.devices) { device in
                            NavigationLink(value: device.id) {
                                OwnedDeviceRow(device: device)
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets { collection.remove(section.devices[index].id) }
                        }
                    }
                }

                if collection.devices.isEmpty {
                    Section {
                        Text("Add the devices you keep, with the version each one runs. Add from here with +, or from any device under Devices.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("My Devices")
            .searchable(text: $search, prompt: Text("Name, model, serial or version"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add Device", systemImage: "plus") { adding = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Export", systemImage: "square.and.arrow.up") {
                        ShareLink(item: collection.text()) {
                            Label("Share as Text", systemImage: "doc.plaintext")
                        }
                        if let data = try? collection.backup() {
                            ShareLink(item: CollectionBackupFile(data: data),
                                      preview: SharePreview(String(localized: "Collection backup"))) {
                                Label("Back Up…", systemImage: "externaldrive")
                            }
                        }
                        Button("Restore from Backup…", systemImage: "arrow.counterclockwise") { importing = true }
                    }
                }
            }
            .overlay {
                if !search.isEmpty, sections.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .navigationDestination(for: String.self) { DeviceDetailView(identifier: $0) }
            .navigationDestination(for: OwnedDevice.ID.self) { OwnedDeviceView(id: $0) }
            .navigationDestination(for: Coverage.self) { _ in CoverageView() }
            .refreshable { await feed.load() }
            .task { if feed.entries.isEmpty { await feed.load() } }
            .sheet(isPresented: $adding) {
                AddDeviceSheet { device in path.append(collection.add(device)) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                restore(result)
            }
            .alert("Restore", isPresented: Binding(get: { restored != nil }, set: { if !$0 { restored = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(restored ?? "")
            }
        }
    }

    private var coveredCount: Int {
        Set(collection.owned.filter(\.isHandheld).compactMap(\.installedMajor))
            .intersection(feed.handheldMajors).count
    }

    private var sections: [(title: String, devices: [OwnedDevice])] {
        let matching = collection.devices.filter { search.isEmpty || $0.matches(search) }
        let owned = matching.filter { !$0.wishlist }
        var out: [(String, [OwnedDevice])] = collection.groups.compactMap { group in
            let mine = owned.filter { $0.group == group }
            return mine.isEmpty ? nil : (group, mine)
        }
        let ungrouped = owned.filter { $0.group.isEmpty }
        if !ungrouped.isEmpty {
            out.append((collection.groups.isEmpty ? String(localized: "Collection") : String(localized: "Other devices"), ungrouped))
        }
        let wished = matching.filter(\.wishlist)
        if !wished.isEmpty { out.append((String(localized: "Wishlist"), wished)) }
        return out
    }

    private func restore(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let count = try collection.restore(from: Data(contentsOf: url))
            restored = String(format: String(localized: "%lld devices restored."), count)
        } catch {
            restored = String(format: String(localized: "This file could not be read as a backup: %@"),
                              error.localizedDescription)
        }
    }
}

extension OwnedDevice {
    /// The device in hand, with what it runs already filled in.
    static func thisDevice() -> OwnedDevice {
        let mine = ThisDevice.current
        var device = OwnedDevice(identifier: mine.identifier)
        device.installedVersion = mine.version
        device.installedBuild = mine.build
        return device
    }
}

struct OwnedDeviceRow: View {
    @Environment(ReleaseFeed.self) private var feed
    let device: OwnedDevice

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: DeviceSymbol.of(device.identifier))
                .font(.title3).foregroundStyle(.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.title)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !device.wishlist { badge }
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if !device.nickname.isEmpty { parts.append(device.name) }
        parts.append(device.identifier)
        if !device.installedVersion.isEmpty { parts.append(device.installedVersion) }
        if !device.color.isEmpty { parts.append(device.color) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var badge: some View {
        if !device.installedBuild.isEmpty {
            let updates = feed.updates(for: device)
            if let release = updates.release {
                Text(release.entry.release.displayVersion)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(.tint.opacity(0.15), in: .capsule)
                    .accessibilityLabel(Text(String(format: String(localized: "%@ available"),
                                                    release.entry.release.displayVersion)))
            } else if !feed.entries.isEmpty {
                Image(systemName: "checkmark.circle").foregroundStyle(.green)
                    .accessibilityLabel(Text("up to date"))
            }
        }
    }
}

enum DeviceSymbol {
    static func of(_ identifier: String) -> String {
        if identifier.hasPrefix("iPad") { return "ipad" }
        if identifier.hasPrefix("iPod") { return "ipodtouch" }
        if identifier.hasPrefix("AppleTV") { return "appletv" }
        if identifier.hasPrefix("AudioAccessory") { return "homepod" }
        if identifier.hasPrefix("RealityDevice") { return "visionpro" }
        if identifier.hasPrefix("Mac") { return "macbook" }
        return "iphone"
    }
}

/// One device kept: everything recorded about it, edited in place.
struct OwnedDeviceView: View {
    @Environment(ReleaseFeed.self) private var feed
    @Environment(\.dismiss) private var dismiss
    @State private var collection = DeviceCollection.shared
    @State private var deleting = false
    let id: OwnedDevice.ID

    var body: some View {
        if let device = collection.binding(for: id) {
            form(device)
        } else {
            ContentUnavailableView("This device is no longer in the collection", systemImage: "tray")
        }
    }

    private func form(_ device: Binding<OwnedDevice>) -> some View {
        let builds = feed.everyBuild(of: device.wrappedValue.identifier)
        return Form {
            Section {
                LabeledContent("Model", value: device.wrappedValue.name)
                LabeledContent("Identifier") {
                    Text(device.wrappedValue.identifier).font(.body.monospaced()).textSelection(.enabled)
                }
                NavigationLink(value: device.wrappedValue.identifier) {
                    Text("Builds for This Model")
                }
            }

            Section {
                Toggle("On the Wishlist", isOn: device.wishlist)
            } footer: {
                if device.wrappedValue.wishlist {
                    Text("Not owned yet. Turn this off once it is found.")
                }
            }

            if !device.wrappedValue.wishlist {
                software(device, builds: builds)
            }

            Section("Details") {
                TextField("Nickname", text: device.nickname)
                HStack {
                    TextField("Group", text: device.group)
                    if !collection.groups.isEmpty {
                        Menu {
                            ForEach(collection.groups, id: \.self) { group in
                                Button(group) { device.wrappedValue.group = group }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                        }
                        .accessibilityLabel(Text("Choose a group"))
                    }
                }
                TextField("Serial Number", text: device.serial)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("Color", text: device.color)
            }

            Section {
                ForEach(device.fields) { $field in
                    HStack {
                        TextField("Name", text: $field.name)
                            .frame(maxWidth: 130, alignment: .leading)
                            .foregroundStyle(.secondary)
                        TextField("Value", text: $field.value)
                    }
                }
                .onDelete { device.wrappedValue.fields.remove(atOffsets: $0) }
                Button("Add Field", systemImage: "plus") {
                    device.wrappedValue.fields.append(.init())
                }
            } header: {
                Text("Custom Fields")
            } footer: {
                Text("Storage, condition, where it came from, what it cost — whatever is worth keeping.")
            }

            Section("Notes") {
                TextField("Notes", text: device.notes, axis: .vertical)
                    .lineLimit(3...)
            }

            Section {
                Button("Remove from Collection", role: .destructive) { deleting = true }
            } footer: {
                Text(String(format: String(localized: "Added %@"),
                            device.wrappedValue.added.formatted(date: .long, time: .omitted)))
            }
        }
        .navigationTitle(device.wrappedValue.title)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove this device from the collection?", isPresented: $deleting,
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                dismiss()
                collection.remove(id)
            }
        }
    }

    @ViewBuilder
    private func software(_ device: Binding<OwnedDevice>, builds: [ReleaseFeed.DeviceBuild]) -> some View {
        let value = device.wrappedValue
        Section {
            Picker("Installed", selection: Binding(
                get: { value.installedBuild },
                set: { build in
                    device.wrappedValue.installedBuild = build
                    device.wrappedValue.installedVersion =
                        builds.first { $0.entry.release.build == build }?.entry.release.displayVersion ?? ""
                }
            )) {
                Text("Not recorded").tag("")
                // A build recorded by hand, or one the catalog has since
                // dropped, is still what is installed.
                if !value.installedBuild.isEmpty,
                   !builds.contains(where: { $0.entry.release.build == value.installedBuild }) {
                    Text("\(value.installedVersion) (\(value.installedBuild))").tag(value.installedBuild)
                }
                ForEach(builds) { build in
                    Text("\(build.entry.release.displayVersion) (\(build.entry.release.build))")
                        .tag(build.entry.release.build)
                }
            }
            .pickerStyle(.navigationLink)

            if value.identifier == ThisDevice.current.identifier,
               value.installedBuild != ThisDevice.current.build {
                Button(String(format: String(localized: "Use This %@'s Version"), ThisDevice.current.kindName),
                       systemImage: "iphone.and.arrow.forward") {
                    device.wrappedValue.installedBuild = ThisDevice.current.build
                    device.wrappedValue.installedVersion = ThisDevice.current.version
                }
            }

            if !value.installedBuild.isEmpty {
                let updates = feed.updates(for: value)
                if let release = updates.release {
                    update(release, beta: false)
                }
                if let beta = updates.beta {
                    update(beta, beta: true)
                }
                if updates.release == nil, updates.beta == nil, !feed.entries.isEmpty {
                    Label("Up to date with what Apple signs", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                }
            }
        } header: {
            Text("Software")
        } footer: {
            Text("Only builds Apple is signing now are offered as updates. Betas are listed whether or not the timeline shows them.")
        }
    }

    private func update(_ build: ReleaseFeed.DeviceBuild, beta: Bool) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: String(localized: "%1$@ (%2$@) available"),
                            build.entry.release.displayVersion, build.entry.release.build))
                Text(beta ? "Beta and RC" : "Release").font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: beta ? "flask" : "arrow.up.circle.fill").foregroundStyle(.tint)
        }
        .linkMenu(for: build.firmware)
    }
}

/// Every model the catalog knows, to pick the one being added.
struct AddDeviceSheet: View {
    @Environment(ReleaseFeed.self) private var feed
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var wishlist = false
    let onAdd: (OwnedDevice) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Add to", selection: $wishlist) {
                        Text("Collection").tag(false)
                        Text("Wishlist").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                ForEach(shown, id: \.platform) { group in
                    Section(group.platform.title) {
                        ForEach(group.identifiers, id: \.self) { identifier in
                            Button {
                                var device = identifier == ThisDevice.current.identifier && !wishlist
                                    ? OwnedDevice.thisDevice() : OwnedDevice(identifier: identifier)
                                device.wishlist = wishlist
                                dismiss()
                                onAdd(device)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: DeviceSymbol.of(identifier))
                                        .foregroundStyle(.secondary).frame(width: 26)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(DeviceNames.name(identifier)).foregroundStyle(.primary)
                                        Text(identifier).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text("Name or identifier"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                }
            }
            .overlay {
                if feed.entries.isEmpty, feed.loading { ProgressView() }
            }
        }
    }

    private var shown: [(platform: Platform, identifiers: [String])] {
        guard !search.isEmpty else { return feed.devices }
        return feed.devices.compactMap { group -> (platform: Platform, identifiers: [String])? in
            let ids = group.identifiers.filter {
                $0.localizedCaseInsensitiveContains(search)
                || DeviceNames.name($0).localizedCaseInsensitiveContains(search)
            }
            return ids.isEmpty ? nil : (group.platform, ids)
        }
    }
}

/// Which versions of iOS and iPadOS the collection has a device running, and
/// for each one it has not, which of its devices could still be put on it.
struct CoverageView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all, covered, missing
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self {
            case .all: "All"
            case .covered: "Covered"
            case .missing: "Missing"
            }
        }
    }

    private struct Row: Identifiable {
        let major: Int
        /// Devices running it now.
        let running: [OwnedDevice]
        /// Devices Apple will still restore to it, and the build it would be.
        let restorable: [(device: OwnedDevice, build: ReleaseFeed.DeviceBuild)]
        /// Devices that ran it once and can no longer be put back on it.
        let ran: [OwnedDevice]
        var id: Int { major }
        var covered: Bool { !running.isEmpty }
    }

    @Environment(ReleaseFeed.self) private var feed
    @State private var collection = DeviceCollection.shared
    @State private var filter = Filter.all

    var body: some View {
        let rows = self.rows
        let covered = rows.filter(\.covered).count
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(format: String(localized: "%1$lld of %2$lld versions"), covered, rows.count))
                        .font(.title3.weight(.semibold)).monospacedDigit()
                    ProgressView(value: Double(covered), total: Double(max(rows.count, 1)))
                    Text("A version counts once a device in the collection has it installed. Record what each one runs on its own page.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            }

            Section {
                ForEach(rows.filter(shows)) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(title(row.major)).font(.body.weight(row.covered ? .semibold : .regular))
                            Spacer()
                            Image(systemName: row.covered ? "checkmark.circle.fill" : "circle.dashed")
                                .foregroundStyle(row.covered ? .green : .secondary)
                                .accessibilityLabel(row.covered ? Text("Covered") : Text("Missing"))
                        }
                        if row.covered {
                            Text(row.running.map(\.title).joined(separator: ", "))
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !row.restorable.isEmpty {
                            Text(String(format: String(localized: "Can be restored now: %@"),
                                        row.restorable.map { "\($0.device.title) → \($0.build.entry.release.displayVersion)" }
                                            .joined(separator: ", ")))
                                .font(.caption).foregroundStyle(.tint)
                        } else if !row.ran.isEmpty {
                            Text(String(format: String(localized: "Ran on %@, no longer signed"),
                                        row.ran.map(\.title).joined(separator: ", ")))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
        }
        .navigationTitle("OS Coverage")
        .overlay {
            if rows.isEmpty {
                if feed.loading { ProgressView() }
                else { ContentUnavailableView("Nothing in the catalog yet", systemImage: "tray") }
            }
        }
    }

    private func shows(_ row: Row) -> Bool {
        switch filter {
        case .all: true
        case .covered: row.covered
        case .missing: !row.covered
        }
    }

    /// Apple's own name at the time: iPhone OS until 4, iPadOS from 13.
    private func title(_ major: Int) -> String {
        switch major {
        case ..<4: "iPhone OS \(major)"
        case 13...: "iOS \(major) · iPadOS \(major)"
        default: "iOS \(major)"
        }
    }

    private var rows: [Row] {
        let devices = collection.owned.filter(\.isHandheld)
        // Each model's builds are read once, however many of it are kept.
        var builds: [String: [ReleaseFeed.DeviceBuild]] = [:]
        for identifier in Set(devices.map(\.identifier)) {
            builds[identifier] = feed.everyBuild(of: identifier).filter { $0.entry.channel == .release }
        }
        return feed.handheldMajors.map { major in
            let running = devices.filter { $0.installedMajor == major }
            var restorable: [(OwnedDevice, ReleaseFeed.DeviceBuild)] = []
            var ran: [OwnedDevice] = []
            for device in devices where device.installedMajor != major {
                let mine = builds[device.identifier, default: []].filter { $0.entry.release.major == major }
                if let signed = mine.first(where: { $0.firmware.signed == true }) {
                    restorable.append((device, signed))
                } else if !mine.isEmpty {
                    ran.append(device)
                }
            }
            return Row(major: major, running: running, restorable: restorable, ran: ran)
        }
    }
}
