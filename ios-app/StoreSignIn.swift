import Foundation
import SideInstallerFFI

/// Installs SideStore and AltStore already signed in with the Apple ID that
/// signs them.
///
/// Neither has a way to be told an account that doesn't end in a question, so
/// iLoader X adds a small library of its own to the store it signs,
/// SignInCourier (signin-courier/), and leaves a note in the store's container
/// once it's installed. The first time the store opens, the library moves the
/// note into the store's Keychain, marks the account active in its database,
/// and deletes the note.
///
/// SideStore takes a developer-portal token in place of the password, so it's
/// never given the password. The token comes from a sign-in of its own
/// (`Own`, made by `Engine.storeSignIn`): iLoader X's works only with iLoader
/// X's anisette identity, which SideStore can't show Apple. AltStore, and
/// SideStore builds from before it kept tokens, sign in with the password only:
/// they get it once the user says so, and otherwise ask for it as ever.
///
/// A SideStore that asks for the Apple ID itself may still carry the library.
/// SideStore 0.7.0 cleans up at its first launch, and with it goes what
/// `SideStoreAnisetteHandoff` has just set for its sign-in. The note then holds
/// no account, only that those settings are to be put back (`settingsNote`).
enum StoreSignIn {

    /// Settings: SideStore opens signed in. On unless turned off.
    static let key = "signsIntoStores"
    /// Settings: a store that needs the password for that gets it without a
    /// question. Off unless turned on.
    static let passwordKey = "handsStoresPassword"

    static var isOn: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
    static var mayHandPassword: Bool { UserDefaults.standard.bool(forKey: passwordKey) }

    /// The library's name in the store's Frameworks folder, and how the
    /// store's binary asks for it.
    static let libraryName = "SignInCourier.dylib"
    /// From the store's own binary: LiveContainer has dyld take SideStore's
    /// for the app's executable before it opens it, so `@executable_path`
    /// isn't the app's folder there.
    static let loadPath = "@loader_path/Frameworks/SignInCourier.dylib"

    /// Where `loadPath` looks for the library, for the store with that binary.
    static func libraryURL(besides executable: URL) -> URL {
        executable.deletingLastPathComponent().appendingPathComponent("Frameworks/" + libraryName)
    }
    /// In every SideStore build that signs in with a token: the Keychain name
    /// it keeps it under.
    private static let tokenMarker = Data("appleIDXcodeToken".utf8)
    /// In every SideStore build that resets its anisette settings at its first
    /// launch: the file that says it has (its `MaintenanceManager`).
    private static let cleanUpMarker = Data(".maintenance_counter".utf8)
    /// How long a store that isn't opened keeps its note. The library throws
    /// away an older one unread.
    static let noteLifetime: TimeInterval = 7 * 86_400

    /// A store as found in an unpacked app.
    struct Store: Equatable {
        enum Kind: Equatable { case sideStore, sideStoreInLiveContainer, altStore }
        let kind: Kind
        /// The binary to load the library, inside the app.
        let executable: URL
        /// It signs in with a token.
        let takesToken: Bool
        /// Its first launch resets the anisette settings it was installed with.
        var resetsSettings = false

        /// How the user knows it.
        var name: String { kind == .altStore ? AltStorePairingHandoff.appName : "SideStore" }

        /// The Keychain services it may keep its sign-in under: SideStore uses
        /// LiveContainer's bundle ID inside it, and its own in older builds.
        var services: [String] {
            switch kind {
            case .sideStore:                ["com.SideStore.SideStore"]
            case .sideStoreInLiveContainer: ["com.kdt.livecontainer", "com.SideStore.SideStore"]
            case .altStore:                 ["com.rileytestut.AltStore"]
            }
        }

        /// Where the note goes, relative to the installed app's container: the
        /// store's own Library, which isn't shown in the Files app (in
        /// LiveContainer it's inside Documents, which is).
        var notePath: String {
            let home = kind == .sideStoreInLiveContainer ? "Documents/SideStore/" : ""
            return home + "Library/Preferences/signin-courier.plist"
        }
    }

    // MARK: Before signing

    /// The store in the unpacked app at `app`, nil for any other app.
    static func store(inAppAt app: URL) -> Store? {
        func plist(_ bundle: URL) -> [String: Any]? {
            guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist")) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        }
        /// As published, or with the team an earlier signing added.
        func named(_ id: String, _ base: String) -> Bool { id == base || id.hasPrefix(base + ".") }
        guard let info = plist(app), let id = info["CFBundleIdentifier"] as? String,
              let name = info["CFBundleExecutable"] as? String else { return nil }

        let kind: Store.Kind
        let executable: URL
        if named(id, "com.SideStore.SideStore") {
            (kind, executable) = (.sideStore, app.appendingPathComponent(name))
        } else if AltStorePairingHandoff.isAltStore(bundleID: id) {
            (kind, executable) = (.altStore, app.appendingPathComponent(name))
        } else {
            let framework = app.appendingPathComponent("Frameworks/SideStoreApp.framework", isDirectory: true)
            guard let guest = plist(framework), named(guest["CFBundleIdentifier"] as? String ?? "", "com.SideStore.SideStore"),
                  let guestName = guest["CFBundleExecutable"] as? String else { return nil }
            (kind, executable) = (.sideStoreInLiveContainer, framework.appendingPathComponent(guestName))
        }
        guard let binary = try? Data(contentsOf: executable, options: .mappedIfSafe) else { return nil }
        return Store(kind: kind, executable: executable,
                     takesToken: kind != .altStore && binary.range(of: tokenMarker) != nil,
                     resetsSettings: kind != .altStore && binary.range(of: cleanUpMarker) != nil)
    }

    /// True when the app at `path`, unpacked or signed, carries the library
    /// where its store looks for it.
    static func isCarried(byAppAt path: String) -> Bool {
        guard let store = store(inAppAt: URL(fileURLWithPath: path)) else { return false }
        return FileManager.default.fileExists(atPath: libraryURL(besides: store.executable).path)
    }

    /// The app to sign for `ipa`, an IPA or an app already unpacked, and the
    /// store in it: unpacked when it's one, as it was with nil when it isn't or
    /// Settings has stores ask for themselves. Blocking: the sign queues call it.
    static func unpack(ipa: String, log: (String) -> Void) -> (app: String, store: Store?) {
        guard isOn else { return (ipa, nil) }
        let isUnpacked = (ipa as NSString).pathExtension == "app"
        if !isUnpacked {
            // Unpacking takes a while: only for an app that can be a store.
            guard let id = IPALibrary.appInfo(at: URL(fileURLWithPath: ipa))?.bundleID,
                  ["com.SideStore.SideStore", "com.rileytestut.AltStore", "com.kdt.livecontainer"]
                    .contains(where: { id == $0 || id.hasPrefix($0 + ".") }) else { return (ipa, nil) }
        }
        var app = ipa
        if !isUnpacked {
            var unpacked: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            guard si_extract_ipa(ipa, &unpacked, &error) == 0, let unpacked else {
                log("Couldn't unpack the store to have it open signed in (\(error.map { String(cString: $0) } ?? "no reason")).")
                error.map { si_string_free($0) }
                return (ipa, nil)
            }
            app = String(cString: unpacked)
            si_string_free(unpacked)
        }
        return (app, store(inAppAt: URL(fileURLWithPath: app)))
    }

    /// Adds the library to `store`, in an unpacked app, before that's signed:
    /// for it to open `signedIn`, or only to keep its settings. If that fails
    /// the store stays as it was, and asks for the Apple ID as ever.
    static func addLibrary(to store: Store, signedIn: Bool, log: (String) -> Void) {
        do {
            try add(to: store)
            log(signedIn ? "Added SignInCourier to the store, so it opens signed in."
                         : "Added SignInCourier to the store, so its first launch keeps the anisette settings it's given.")
        } catch {
            try? FileManager.default.removeItem(at: libraryURL(besides: store.executable))
            log(signedIn ? "⚠️ Couldn't have the store open signed in (\(error.localizedDescription)). It asks for the Apple ID instead."
                         : "⚠️ Couldn't add SignInCourier to the store (\(error.localizedDescription)). Its first launch may reset its anisette settings.")
        }
    }

    static func add(to store: Store) throws {
        guard let library = Bundle.main.url(forResource: "SignInCourier", withExtension: "bin") else {
            throw EngineError.message("SignInCourier is missing from this build of iLoader X")
        }
        let place = libraryURL(besides: store.executable)
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: library).write(to: place)
        // Weakly: should the library ever go missing, the store still opens.
        try MachOEditor.addDylib(loadPath, to: store.executable, weak: true)
    }

    // MARK: After the install

    /// The sign-in an app goes on with by itself, from `si_store_account`.
    struct Own: Decodable, Equatable {
        /// The anisette server it was made with.
        let server: String
        let adsid, token: String
        let token_expires: Double
        let anisette_identifier, anisette_adi_pb: String
        /// The serial number that identity was made with, "" for none.
        var anisette_serial: String? = nil

        var isWhole: Bool {
            ![server, adsid, token, anisette_identifier, anisette_adi_pb].contains(where: \.isEmpty)
        }
    }

    /// How the store being installed is to open.
    enum Choice: Equatable {
        /// It asks for the Apple ID itself.
        case asks
        case own(Own)
        /// With the password, which is all it takes.
        case password
    }

    /// What the user is asked before a store is signed.
    enum Question: Hashable {
        /// `app` needs a sign-in of its own, and Apple a code for it.
        case signIn(app: String)
        /// `app` signs in with the password only: may it have it?
        case password(app: String)
    }

    /// What `si_store_signin` reads off the session.
    struct SignIn: Decodable {
        struct Account: Decodable { let identifier, first_name, last_name: String }
        struct Team: Decodable { let identifier, name: String; let type: Int }
        let email: String
        let certificate, certificate_password: String
        let account: Account
        let team: Team
    }

    /// The note for `store` (its format is in SignInCourier.m); nil when
    /// what that store signs in with is missing: its `own` sign-in, or the
    /// `password`. `ios`: the version on the device it goes on, when known.
    static func note(for store: Store, signIn: SignIn, own: Own?, password: String?, udid: String?, ios: String?,
                     now: Date = Date()) -> [String: Any]? {
        guard !signIn.email.isEmpty, !signIn.team.identifier.isEmpty else { return nil }
        var keychain: [String: Any] = ["appleIDEmailAddress": signIn.email]
        var until = now.addingTimeInterval(noteLifetime)
        if store.takesToken {
            guard let own, own.isWhole else { return nil }
            keychain["appleIDAdsid"] = own.adsid
            keychain["appleIDXcodeToken"] = own.token
            // The token goes with the identity it was issued to.
            keychain["identifier"] = own.anisette_identifier
            keychain["adiPb"] = own.anisette_adi_pb
            if let udid, !udid.isEmpty { keychain["deviceUDID"] = udid }
            if own.token_expires > 0 {
                until = min(until, Date(timeIntervalSince1970: own.token_expires))
            }
        } else {
            guard let password, !password.isEmpty else { return nil }
            keychain["appleIDPassword"] = password
        }
        if let p12 = Data(base64Encoded: signIn.certificate), !p12.isEmpty {
            keychain["signingCertificate"] = p12
            keychain["signingCertificatePassword"] = signIn.certificate_password
        }
        var defaults: [String: Any] = [:]
        // Signing has just registered the device with this team.
        if store.takesToken { defaults["isDeviceRegistered"] = true }
        if signIn.team.type == 1, store.kind == .altStore || limitsActiveApps(ios) { defaults["activeAppsLimit"] = 3 }
        return [
            "format": 1,
            "until": until,
            "services": store.services,
            "keychain": keychain,
            "defaults": defaults,
            "account": ["identifier": signIn.account.identifier, "appleID": signIn.email,
                        "firstName": signIn.account.first_name, "lastName": signIn.account.last_name],
            "team": ["identifier": signIn.team.identifier, "name": signIn.team.name, "type": signIn.team.type],
        ]
    }

    /// The note for a store that carries the library and isn't handed a sign-in:
    /// its settings are kept, and it asks for the Apple ID. It holds nothing
    /// secret, so it may wait for long.
    static func settingsNote(now: Date = Date()) -> [String: Any] {
        ["format": 1, "until": now.addingTimeInterval(365 * 86_400), "keeps": true]
    }

    /// Whether `data`, an `Account.sideconf`, is one SideStore builds with a
    /// file password can't import: a plain one, from another installer or an
    /// earlier build. They ask for the password at every launch, and none opens
    /// it. An encrypted one is the user's own export.
    static func isPlainAccountFile(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// Whether SideStore keeps to iOS's 3 apps for a free Apple ID on `ios`:
    /// it doesn't where the limit could be lifted, before 18.7.2 and on
    /// 26.0 and 26.0.1.
    static func limitsActiveApps(_ ios: String?) -> Bool {
        guard let ios else { return false }
        let first = ios.hasPrefix("18.") ? "18.7.2" : "26.0.2"
        return ios.compare(first, options: .numeric) != .orderedAscending
    }
}
