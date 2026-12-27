import SwiftUI

// MARK: - Models

/// What the developer portal holds for the team, decoded from `si_portal`'s
/// overview.
struct PortalOverview: Decodable, Equatable {
    struct Device: Decodable, Equatable, Identifiable {
        /// Apple's id for it, "" when it gives none.
        let device_id: String
        let name, udid, status: String
        var id: String { udid }

        enum CodingKeys: String, CodingKey {
            case device_id = "id", name, udid, status
        }

        /// Off the team, though Apple still lists it.
        var isDisabled: Bool { status == "r" || status == "d" }
    }

    struct Group: Decodable, Equatable, Identifiable {
        let id, identifier, name: String
    }

    struct Profile: Decodable, Equatable, Identifiable {
        let id, name, identifier: String
        /// Made and renewed by Apple for Xcode, rather than by hand.
        let managed: Bool
        /// Unix seconds, 0 when Apple gives no date.
        let expires: Int64

        var expiry: Date? { expires > 0 ? Date(timeIntervalSince1970: TimeInterval(expires)) : nil }
    }

    let team_id: String
    let team_name: String
    let devices: [Device]
    let app_ids: [AppIdentifier]
    let groups: [Group]
    /// How many App IDs the team can still make, of how many; nil when Apple
    /// doesn't say (a paid team's).
    let app_ids_left: Int?
    let app_ids_max: Int?
    /// Why the groups couldn't be listed, which leaves the rest usable.
    let groups_error: String?
    let profiles: [Profile]
    /// Why the profiles couldn't be listed.
    let profiles_error: String?
}

/// A profile downloaded from the portal, decoded from `si_portal`.
struct PortalProfile: Decodable, Equatable {
    let name, uuid: String
    /// The .mobileprovision, in base64.
    let data: String
}

/// What the portal's forms take, checked before Apple is asked. Static, so
/// it's tested without an Apple ID.
enum PortalInput {
    /// A UDID as Apple registers it: 40 hexadecimal digits, or 8 and 16 with
    /// a dash (iPhone XS and later). Nil for anything else.
    static func udid(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHex = { (part: Substring) in part.allSatisfy { $0.isASCII && $0.isHexDigit } }
        if text.count == 40, isHex(text[...]) { return text.lowercased() }
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 8, parts[1].count == 16, parts.allSatisfy(isHex) else { return nil }
        return text.uppercased()
    }

    /// A bundle identifier (letters, digits, dashes and dots, two parts or
    /// more); nil for anything else.
    static func identifier(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.count <= 200, parts.count >= 2, parts.allSatisfy({ part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else { return nil }
        return text
    }

    /// A group's identifier, with the "group." it starts with.
    static func group(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return identifier(text.hasPrefix("group.") ? text : "group." + text)
    }
}

// MARK: - Manager

/// Drives Tools › Developer portal: the devices, App IDs and app groups
/// registered for the team that signs and its provisioning profiles, what can
/// be added, renamed and deleted there, and the app groups an App ID may use. Signs in with Tools ›
/// Entitlements' manager, so both use one sign-in.
@MainActor
final class PortalManager: ObservableObject {

    @Published private(set) var overview: PortalOverview?
    /// What's being asked of Apple right now, shown on the button; nil when
    /// nothing is.
    @Published private(set) var status: String?
    @Published var lastError: String?
    @Published var lastSuccess: String?

    private var engine: Engine { Engine.shared }
    private var didAutoLoad = false

    var isWorking: Bool { status != nil }

    var popups: [ToolPopup] {
        lastError.map { [.error($0)] } ?? lastSuccess.map { [.success($0)] } ?? []
    }

    func closePopup(_ popup: ToolPopup) {
        switch popup {
        case .error:   lastError = nil
        case .success: lastSuccess = nil
        }
    }

    /// The Apple ID changed: what was read is another account's.
    func signOut() {
        overview = nil
        assigned = [:]
        didAutoLoad = false
    }

    /// Reads once when the page opens with an Apple ID saved.
    func autoLoad(_ account: EntitlementsManager) {
        guard !didAutoLoad, overview == nil, !isWorking,
              !engine.normalizedAppleID.isEmpty, !engine.applePassword.isEmpty else { return }
        didAutoLoad = true
        load(account)
    }

    func load(_ account: EntitlementsManager) {
        run(L("Reading the portal"), account, log: "reading the team's devices, App IDs and groups") { }
    }

    func addDevice(name: String, udid: String, _ account: EntitlementsManager) {
        guard let udid = PortalInput.udid(udid) else {
            lastError = L("That isn't a UDID. It's 40 letters and digits, or 8 and 16 with a dash between them.")
            return
        }
        let name = named(name, or: "iPhone")
        run(L("Registering"), account, log: "registering a device") { [self] in
            _ = try await account.portal(["do": "add_device", "name": name, "udid": udid])
            lastSuccess = L("%@ is registered. Apps signed from now on can be installed on it.", name)
        }
    }

    func addAppID(name: String, identifier: String, _ account: EntitlementsManager) {
        guard let identifier = PortalInput.identifier(identifier) else { return refuseIdentifier() }
        run(L("Creating"), account, log: "creating App ID \(identifier)") { [self] in
            _ = try await account.portal(["do": "add_app_id", "name": named(name, or: identifier), "identifier": identifier])
            lastSuccess = L("%@ created.", identifier)
        }
    }

    func addGroup(name: String, identifier: String, _ account: EntitlementsManager) {
        guard let identifier = PortalInput.group(identifier) else { return refuseIdentifier() }
        run(L("Creating"), account, log: "creating \(identifier)") { [self] in
            _ = try await account.portal(["do": "add_group", "name": named(name, or: identifier), "identifier": identifier])
            lastSuccess = L("%@ created.", identifier)
        }
    }

    func delete(_ appID: AppIdentifier, _ account: EntitlementsManager) {
        run(L("Deleting"), account, log: "deleting App ID \(appID.identifier)") { [self] in
            _ = try await account.portal(["do": "delete_app_id", "id": appID.appIdId])
            lastSuccess = L("%@ deleted.", appID.identifier)
        }
    }

    func delete(_ group: PortalOverview.Group, _ account: EntitlementsManager) {
        run(L("Deleting"), account, log: "deleting \(group.identifier)") { [self] in
            _ = try await account.portal(["do": "delete_group", "id": group.id])
            lastSuccess = L("%@ deleted.", group.identifier)
        }
    }

    func delete(_ device: PortalOverview.Device, _ account: EntitlementsManager) {
        run(L("Deleting"), account, log: "taking a device off the team") {
            _ = try await account.portal(["do": "delete_device", "udid": device.udid, "id": device.device_id])
        }
    }

    /// Deletes `profiles`. What Apple said of the first it kept is told, with
    /// the rest gone.
    func delete(_ profiles: [PortalOverview.Profile], _ account: EntitlementsManager) {
        let ids = profiles.map(\.id).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }
        run(L("Deleting"), account, log: "deleting \(ids.count) profile(s)") { [self] in
            struct Kept: Decodable { let count: Int; let why: String }
            let kept = try JSONDecoder().decode(Kept.self, from: await account.portal(["do": "delete_profiles", "ids": ids]))
            if kept.count > 0 { lastError = L("Apple kept %d of %d: %@", kept.count, ids.count, kept.why) }
        }
    }

    func rename(_ group: PortalOverview.Group, to name: String, _ account: EntitlementsManager) {
        let name = named(name, or: group.name)
        run(L("Asking Apple"), account, log: "renaming \(group.identifier)") {
            _ = try await account.portal(["do": "rename_group", "id": group.id, "identifier": group.identifier, "name": name])
        }
    }

    func rename(_ device: PortalOverview.Device, to name: String, _ account: EntitlementsManager) {
        let name = named(name, or: device.name)
        run(L("Asking Apple"), account, log: "renaming a device") {
            _ = try await account.portal(["do": "rename_device", "udid": device.udid, "id": device.device_id,
                                          "name": name, "status": device.status])
        }
    }

    /// The groups each App ID has, by Apple's id for it, once read or set: only
    /// its profile says.
    @Published private(set) var assigned: [String: [String]] = [:]

    /// The groups `appID` has now: none with the capability off, nil until read
    /// with it on.
    func groups(of appID: AppIdentifier) -> [String]? {
        assigned[appID.appIdId] ?? (appID.grouped ? nil : [])
    }

    /// Reads which app groups `appID` has now, before others are put in their
    /// place.
    func readGroups(of appID: AppIdentifier, _ account: EntitlementsManager) {
        run(L("Asking Apple"), account, log: "reading \(appID.identifier)'s app groups", reloads: false) { [self] in
            let answer = try await account.portal(["do": "groups_of", "id": appID.appIdId])
            assigned[appID.appIdId] = try JSONDecoder().decode([String].self, from: answer)
        }
    }

    /// Lets `appID` use these app groups and no others.
    func setGroups(_ chosen: [PortalOverview.Group], of appID: AppIdentifier, _ account: EntitlementsManager) {
        run(L("Asking Apple"), account, log: "giving \(appID.identifier) \(chosen.count) app group(s)") { [self] in
            _ = try await account.portal(["do": "set_groups", "id": appID.appIdId, "groups": chosen.map(\.id),
                                          "grouped": appID.grouped])
            assigned[appID.appIdId] = chosen.map(\.identifier).sorted()
            lastSuccess = L("Saved. %@ gets its app groups once it's signed and installed again.", appID.displayName)
        }
    }

    /// Downloads the App ID's profile and offers it to Files, AirDrop or
    /// another app.
    func shareProfile(of appID: AppIdentifier, _ account: EntitlementsManager) {
        share(["do": "profile", "id": appID.appIdId], as: appID.identifier, account)
    }

    /// The same for one of the listed profiles.
    func share(_ profile: PortalOverview.Profile, _ account: EntitlementsManager) {
        share(["do": "listed_profile", "id": profile.id], as: profile.name.isEmpty ? profile.id : profile.name, account)
    }

    private func share(_ request: [String: Any], as name: String, _ account: EntitlementsManager) {
        run(L("Downloading the profile"), account, log: "downloading \(name)'s profile", reloads: false) {
            let answer = try await account.portal(request)
            let profile = try JSONDecoder().decode(PortalProfile.self, from: answer)
            guard let data = Data(base64Encoded: profile.data), !data.isEmpty else {
                throw EngineError.message(L("Apple's answer has no profile in it."))
            }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("profile-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(
                String(name.map { "/:\n".contains($0) ? "-" : $0 }.prefix(100)) + ".mobileprovision")
            try data.write(to: file, options: .atomic)
            ShareOnce.present(file)
        }
    }

    // MARK: Helpers

    /// One request at a time, and the lists read again after it, so the page
    /// shows what the portal holds rather than what was asked of it.
    private func run(_ status: String, _ account: EntitlementsManager, log: String, reloads: Bool = true,
                     _ work: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        self.status = status
        lastError = nil
        lastSuccess = nil
        engine.log("Portal: \(log) …")
        Task {
            do {
                try await work()
                if reloads {
                    self.status = L("Reading the portal")
                    let answer = try await account.portal(["do": "overview"])
                    overview = try JSONDecoder().decode(PortalOverview.self, from: answer)
                }
                engine.log("Portal: done.")
            } catch is CancellationError {
                // Another Apple ID now: nothing to report.
                lastSuccess = nil
            } catch {
                lastSuccess = nil
                lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
                engine.log("⛔️ Portal: \(lastError ?? "failed")")
            }
            self.status = nil
        }
    }

    private func named(_ name: String, or fallback: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }

    private func refuseIdentifier() {
        lastError = L("That isn't an identifier. It's two or more parts with dots between them, such as com.example.app, in letters, digits and dashes.")
    }
}

// MARK: - View

/// Tools › Developer portal. Pushed from Tools, whose `NavigationStack` this
/// relies on.
struct PortalView: View {
    @Environment(Engine.self) private var engine
    /// Observed so labels redraw when the language changes.
    @EnvironmentObject private var loc: Localizer
    @ObservedObject var manager: PortalManager
    let account: EntitlementsManager

    @State private var showSettings = false
    @State private var form: Form?
    @State private var name = ""
    @State private var value = ""
    @State private var deletion: Deletion?
    @State private var renaming: Renaming?
    /// The App ID whose app groups are being picked.
    @State private var grouping: AppIdentifier?

    /// What's being added.
    private enum Form: Identifiable {
        case device, appID, group
        var id: Self { self }

        var title: String {
            switch self {
            case .device: L("Register a device")
            case .appID:  L("New App ID")
            case .group:  L("New app group")
            }
        }

        var message: String {
            switch self {
            case .device: L("A team's profiles hold every device registered with it. A free Apple ID can't take one off again.")
            case .appID:  L("A free Apple ID makes 10 App IDs in 7 days, and deleting one doesn't give its place back sooner.")
            case .group:  L("Apps of the same team that share a group can share files.")
            }
        }

        /// What the second field takes.
        var prompt: String {
            switch self {
            case .device: "UDID"
            case .appID:  "com.example.app"
            case .group:  "group.com.example.app"
            }
        }
    }

    private enum Deletion {
        case appID(AppIdentifier), group(PortalOverview.Group), device(PortalOverview.Device)
        case profile(PortalOverview.Profile), allProfiles([PortalOverview.Profile])

        var title: String {
            switch self {
            case .appID(let appID):     L("Delete %@?", appID.identifier)
            case .group(let group):     L("Delete %@?", group.identifier)
            case .device:               L("Remove this device?")
            case .profile:              L("Delete this profile?")
            case .allProfiles(let all): L("Delete all %d profiles?", all.count)
            }
        }

        var confirm: String {
            switch self {
            case .device:      L("Remove")
            case .allProfiles: L("Delete all")
            default:           L("Delete")
            }
        }

        var message: String {
            switch self {
            case .appID: L("The app that uses it opens until its profile runs out, but can't be refreshed: it needs a new App ID.")
            case .group: L("Apps that share files through it can't be refreshed until it's made again.")
            case .device(let device):
                L("Profiles made for “%@” stop counting for it. Apple may keep it in the list as disabled, and on a paid team it still takes its place this membership year.", device.name)
            case .profile(let profile):
                L("“%@” goes from Apple's portal. Installed apps keep opening until they expire.", profile.name)
            case .allProfiles:
                L("Those made by hand too. Installed apps keep opening until they expire, and Apple makes a new profile at the next install or refresh.")
            }
        }
    }

    private enum Renaming {
        case group(PortalOverview.Group), device(PortalOverview.Device)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header.cascadeItem(0)
                loadButton.cascadeItem(1)
                if let overview = manager.overview {
                    devicesCard(overview).cascadeItem(2)
                    appIDsCard(overview).cascadeItem(3)
                    groupsCard(overview).cascadeItem(4)
                    profilesCard(overview).cascadeItem(5)
                }
                anisetteCard.cascadeItem(6)
            }
            .padding(20)
            .pageColumn()
            .animation(.smooth(duration: 0.35), value: manager.overview)
            .animation(.smooth(duration: 0.3), value: manager.status)
        }
        .background(AppBackground())
        .toolbar { settingsToolbarItem(isPresented: $showSettings) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onAppear { manager.autoLoad(account) }
        .alert(form?.title ?? "", isPresented: Binding(get: { form != nil }, set: { if !$0 { form = nil } }),
               presenting: form) { form in
            TextField(L("Name"), text: $name)
            TextField(form.prompt, text: $value)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(form == .device ? L("Register") : L("Create")) { submit(form) }
            Button(L("Cancel"), role: .cancel) { }
        } message: { form in
            Text(form.message)
        }
        .alert(L("Rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { item in
            TextField(L("Name"), text: $name)
            Button(L("Save")) {
                switch item {
                case .group(let group):   manager.rename(group, to: name, account)
                case .device(let device): manager.rename(device, to: name, account)
                }
            }
            Button(L("Cancel"), role: .cancel) { }
        }
        .sheet(item: $grouping) { appID in
            PortalGroupsSheet(appIdId: appID.appIdId, manager: manager, account: account)
        }
        .alert(deletion?.title ?? "",
               isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
               presenting: deletion) { deletion in
            Button(deletion.confirm, role: .destructive) {
                switch deletion {
                case .device(let device): manager.delete(device, account)
                case .profile(let profile): manager.delete([profile], account)
                case .allProfiles(let all): manager.delete(all, account)
                case .appID(let appID): manager.delete(appID, account)
                case .group(let group): manager.delete(group, account)
                }
            }
            Button(L("Cancel"), role: .cancel) { }
        } message: { deletion in
            Text(deletion.message)
        }
    }

    private func open(_ form: Form, name: String = "", value: String = "") {
        self.name = name
        self.value = value
        self.form = form
    }

    private func submit(_ form: Form) {
        switch form {
        case .device: manager.addDevice(name: name, udid: value, account)
        case .appID:  manager.addAppID(name: name, identifier: value, account)
        case .group:  manager.addGroup(name: name, identifier: value, account)
        }
    }

    // MARK: Header

    private var header: some View {
        BrandHeader(icon: "person.text.rectangle", image: "PortalLogo", title: L("Developer portal")) {
            if let overview = manager.overview {
                StatusDot(text: "\(overview.team_name) (\(overview.team_id))", color: Theme.positive)
                    .transition(.opacity)
            }
        }
    }

    private var loadButton: some View {
        Button { manager.load(account) } label: {
            HStack(spacing: 8) {
                if let status = manager.status {
                    ProgressView()
                    SignInTitle(title: status)
                } else {
                    Image(systemName: manager.overview == nil ? "person.text.rectangle" : "arrow.clockwise")
                        .contentTransition(.symbolEffect(.replace))
                    Text(manager.overview == nil ? L("Read the portal") : L("Reload"))
                }
            }
        }
        .buttonStyle(PrimaryButtonStyle())
        .disabled(manager.isWorking || engine.isRunning)
    }

    // MARK: Anisette

    /// The same switch as Settings › Anisette Server's, where the portal's
    /// sign-in is made.
    private var anisetteCard: some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(title: L("Anisette"), systemImage: "desktopcomputer")
                Toggle(L("Make anisette on this iPhone"), isOn: Binding(
                    get: { engine.usesOnDeviceAnisette },
                    set: { on in
                        engine.setOnDeviceAnisette(on)
                        // The page's session is with the other's identity.
                        account.signOut()
                        manager.signOut()
                    }))
                    .font(.subheadline)
                Text(engine.usesOnDeviceAnisette
                     ? L("With macOS's own code, downloaded from Apple. No anisette server is used.")
                     : L("Anisette comes from the servers in Settings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                NavigationLink {
                    AnisetteClientView()
                } label: {
                    Label(L("Client configuration"), systemImage: "slider.horizontal.3").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(), sound: .tap)
                .controlSize(.regular)
                ResetAdiRow()
            }
        }
        .disabled(manager.isWorking || engine.isRunning)
    }

    // MARK: Cards

    private func devicesCard(_ overview: PortalOverview) -> some View {
        let mine = engine.deviceUDID ?? DeviceDetails.saved?.udid
        let isMissing = mine.map { udid in
            !overview.devices.contains { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }
        } ?? false
        return card(L("Devices"), "iphone", count: "\(overview.devices.count)", add: {
            // This iPhone, when the team doesn't have it yet.
            open(.device, name: isMissing ? engine.deviceName ?? DeviceDetails.saved?.name ?? "" : "",
                 value: isMissing ? mine ?? "" : "")
        }) {
            rows(overview.devices, empty: L("No devices registered yet.")) { device in
                row(device.name, device.udid,
                    note: device.isDisabled ? L("Disabled")
                        : mine?.caseInsensitiveCompare(device.udid) == .orderedSame ? L("This iPhone") : nil) {
                    Button { UIPasteboard.general.string = device.udid } label: {
                        Label(L("Copy"), systemImage: "doc.on.doc")
                    }
                    renameButton(.device(device), name: device.name)
                    if !device.isDisabled {
                        Button(role: .destructive) { deletion = .device(device) } label: {
                            Label(L("Remove"), systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func appIDsCard(_ overview: PortalOverview) -> some View {
        let count = if let left = overview.app_ids_left, let max = overview.app_ids_max {
            L("%1$d of %2$d left", left, max)
        } else {
            "\(overview.app_ids.count)"
        }
        return card(L("App IDs"), "checkmark.seal", count: count, add: { open(.appID) }) {
            rows(overview.app_ids, empty: L("No App IDs yet.")) { appID in
                row(appID.displayName, appID.identifier,
                    note: ([appID.expires.map { L("until %@", Self.day($0)) }].compactMap { $0 } + appID.capabilities)
                        .joined(separator: " · ")) {
                    Button { manager.shareProfile(of: appID, account) } label: {
                        Label(L("Download profile"), systemImage: "square.and.arrow.down")
                    }
                    Button { grouping = appID } label: {
                        Label(L("App groups"), systemImage: "folder.badge.person.crop")
                    }
                    Button { UIPasteboard.general.string = appID.identifier } label: {
                        Label(L("Copy"), systemImage: "doc.on.doc")
                    }
                    Button(role: .destructive) { deletion = .appID(appID) } label: {
                        Label(L("Delete"), systemImage: "trash")
                    }
                }
            }
            if !overview.app_ids.isEmpty {
                NavigationLink {
                    EntitlementsView(manager: account)
                } label: {
                    Text(L("Add capabilities")).frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle(), sound: .tick)
                .controlSize(.regular)
            }
        }
    }

    private static func day(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(Localizer.locale))
    }

    private func renameButton(_ item: Renaming, name: String) -> some View {
        Button {
            self.name = name
            renaming = item
        } label: { Label(L("Rename"), systemImage: "pencil") }
    }

    private func profilesCard(_ overview: PortalOverview) -> some View {
        card(L("Provisioning profiles"), "doc.badge.gearshape", count: "\(overview.profiles.count)", add: nil) {
            if let error = overview.profiles_error, !error.isEmpty {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                rows(overview.profiles, empty: L("No provisioning profiles yet.")) { profile in
                    row(profile.name, profile.identifier, note: profile.expiry.map {
                        $0 < Date() ? L("Expired %@", Self.day($0)) : L("Expires %@", Self.day($0))
                    }) {
                        Button { manager.share(profile, account) } label: {
                            Label(L("Download profile"), systemImage: "square.and.arrow.down")
                        }
                        Button(role: .destructive) { deletion = .profile(profile) } label: {
                            Label(L("Delete"), systemImage: "trash")
                        }
                    }
                }
                if overview.profiles.count > 1 {
                    Button(role: .destructive) { deletion = .allProfiles(overview.profiles) } label: {
                        Label(L("Delete all"), systemImage: "trash").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle(tint: Theme.negative), sound: .tap)
                    .controlSize(.regular)
                    .disabled(manager.isWorking)
                }
            }
        }
    }

    private func groupsCard(_ overview: PortalOverview) -> some View {
        card(L("App groups"), "folder.badge.person.crop", count: "\(overview.groups.count)", add: { open(.group) }) {
            if let error = overview.groups_error, !error.isEmpty {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                rows(overview.groups, empty: L("No app groups yet.")) { group in
                    row(group.name, group.identifier, note: nil) {
                        Button { UIPasteboard.general.string = group.identifier } label: {
                            Label(L("Copy"), systemImage: "doc.on.doc")
                        }
                        renameButton(.group(group), name: group.name)
                        Button(role: .destructive) { deletion = .group(group) } label: {
                            Label(L("Delete"), systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func card(_ title: String, _ symbol: String, count: String, add: (() -> Void)?,
                      @ViewBuilder content: @escaping () -> some View) -> some View {
        PanelCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    SectionTitle(title: title, systemImage: symbol)
                    Spacer()
                    Text(count)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Theme.control))
                }
                content()
                if let add {
                    Button(action: add) {
                        Label(L("Add"), systemImage: "plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle(), sound: .tap)
                    .controlSize(.regular)
                    .disabled(manager.isWorking)
                }
            }
        }
        .transition(.cardAppear)
    }

    @ViewBuilder
    private func rows<Item: Identifiable>(_ items: [Item], empty: String,
                                          @ViewBuilder row: @escaping (Item) -> some View) -> some View {
        if items.isEmpty {
            Text(empty)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id {
                        Rectangle().fill(Theme.hairline).frame(height: 1)
                    }
                    row(item)
                }
            }
        }
    }

    private func row(_ title: String, _ detail: String, note: String?,
                     @ViewBuilder menu: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let note, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Menu(content: menu) {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(L("Options for %@", title))
            .disabled(manager.isWorking)
        }
        .padding(.vertical, 6)
    }
}

// MARK: - An App ID's app groups

/// Which app groups an App ID may use. Those it has are only in its profile,
/// so they're read there, on a tap, before others are put in their place.
private struct PortalGroupsSheet: View {
    let appIdId: String
    @ObservedObject var manager: PortalManager
    let account: EntitlementsManager

    /// Observed so labels redraw when the language changes.
    @EnvironmentObject private var loc: Localizer
    @Environment(\.dismiss) private var dismiss
    /// The groups ticked, once any was changed.
    @State private var picked: Set<String>?

    private var app: AppIdentifier? { manager.overview?.app_ids.first { $0.appIdId == appIdId } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let app {
                        PanelCard {
                            VStack(alignment: .leading, spacing: 12) {
                                SectionTitle(title: app.displayName, systemImage: "folder.badge.person.crop")
                                content(app, manager.overview?.groups ?? [])
                                if let status = manager.status {
                                    HStack(spacing: 8) {
                                        ProgressView().controlSize(.small)
                                        Text(status).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
                .pageColumn()
            }
            .background(AppBackground())
            .navigationTitle(L("App groups"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done")) { dismiss() }
                }
            }
        }
        // The popup with how it went is under this sheet. An App ID deleted
        // or gone from the list has nothing to show here either.
        .onChange(of: manager.lastError) { _, error in if error != nil { dismiss() } }
        .onChange(of: manager.lastSuccess) { _, success in if success != nil { dismiss() } }
        .onChange(of: app == nil) { _, isGone in if isGone { dismiss() } }
    }

    @ViewBuilder
    private func content(_ app: AppIdentifier, _ groups: [PortalOverview.Group]) -> some View {
        if groups.isEmpty {
            note(L("Your team has no app groups yet. Add one under App groups."))
        } else if let current = manager.groups(of: app) {
            let ticked = picked ?? Set(current)
            note(L("Saving puts these in place of the ones it has."))
            ForEach(groups) { group in
                Toggle(isOn: Binding(get: { ticked.contains(group.identifier) },
                                     set: { isOn in
                                         var next = ticked
                                         if isOn { next.insert(group.identifier) } else { next.remove(group.identifier) }
                                         picked = next
                                     })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).font(.subheadline.weight(.medium))
                        Text(group.identifier)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            Button {
                manager.setGroups(groups.filter { ticked.contains($0.identifier) }, of: app, account)
            } label: {
                Text(L("Save"))
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(manager.isWorking || ticked == Set(current))
        } else {
            note(L("It has app groups on. Apple tells which only in its profile."))
            Button { manager.readGroups(of: app, account) } label: {
                Text(L("Read its app groups")).frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryButtonStyle(), sound: .tap)
            .disabled(manager.isWorking)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
