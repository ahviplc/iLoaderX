import CoreData
import Foundation
import Testing
@testable import iLoaderX

/// What iLoader X leaves a SideStore or AltStore it installs, and what the
/// library it adds does with it.
@Suite("Store sign-in", .serialized)
struct StoreSignInTests {

    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("store-signin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func bundle(_ path: String, id: String, binary: String) throws -> URL {
        let app = folder.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": id, "CFBundleExecutable": "Main"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))
        try Data(binary.utf8).write(to: app.appendingPathComponent("Main"))
        return app
    }

    private let signIn = StoreSignIn.SignIn(
        email: "someone@example.com",
        certificate: Data("p12".utf8).base64EncodedString(), certificate_password: "machine",
        account: .init(identifier: "person", first_name: "Some", last_name: "One"),
        team: .init(identifier: "TEAM123456", name: "Some One", type: 1))

    private let own = StoreSignIn.Own(server: "https://new.ani.sidestore.io", adsid: "adsid", token: "token",
                                      token_expires: 0, anisette_identifier: "identifier", anisette_adi_pb: "adi")

    // MARK: Which store

    @Test("SideStore, AltStore and SideStore in LiveContainer are told apart, and other apps left alone")
    func stores() throws {
        let side = try bundle("Side.app", id: "com.SideStore.SideStore", binary: "…appleIDXcodeToken…")
        #expect(StoreSignIn.store(inAppAt: side)?.kind == .sideStore)
        #expect(StoreSignIn.store(inAppAt: side)?.takesToken == true)
        #expect(StoreSignIn.store(inAppAt: side)?.notePath == "Library/Preferences/signin-courier.plist")

        let old = try bundle("Old.app", id: "com.SideStore.SideStore.TEAM123456", binary: "…appleIDPassword…")
        #expect(StoreSignIn.store(inAppAt: old)?.takesToken == false)

        // Its first launch resets the settings it's installed with.
        #expect(StoreSignIn.store(inAppAt: side)?.resetsSettings == false)
        let nightly = try bundle("New.app", id: "com.SideStore.SideStore", binary: "appleIDXcodeToken….maintenance_counter")
        #expect(StoreSignIn.store(inAppAt: nightly)?.resetsSettings == true)

        let alt = try bundle("Alt.app", id: "com.rileytestut.AltStore", binary: "appleIDXcodeToken")
        #expect(StoreSignIn.store(inAppAt: alt)?.kind == .altStore)
        #expect(StoreSignIn.store(inAppAt: alt)?.takesToken == false)

        let live = try bundle("Live.app", id: "com.kdt.livecontainer", binary: "")
        #expect(StoreSignIn.store(inAppAt: live) == nil)
        _ = try bundle("Live.app/Frameworks/SideStoreApp.framework", id: "com.SideStore.SideStore",
                       binary: "appleIDXcodeToken")
        let inside = try #require(StoreSignIn.store(inAppAt: live))
        #expect(inside.kind == .sideStoreInLiveContainer)
        #expect(inside.executable.path.hasSuffix("SideStoreApp.framework/Main"))
        #expect(inside.notePath.hasPrefix("Documents/SideStore/"))

        let other = try bundle("Other.app", id: "com.SideStore.SideStoreX", binary: "appleIDXcodeToken")
        #expect(StoreSignIn.store(inAppAt: other) == nil)
    }

    // MARK: The note

    private func store(_ kind: StoreSignIn.Store.Kind, takesToken: Bool) -> StoreSignIn.Store {
        .init(kind: kind, executable: folder, takesToken: takesToken)
    }

    @Test("A store that takes the token is never given the password")
    func tokenOnly() throws {
        let note = try #require(StoreSignIn.note(for: store(.sideStore, takesToken: true), signIn: signIn,
                                                 own: own, password: "secret", udid: "udid", ios: "27.0"))
        let keychain = try #require(note["keychain"] as? [String: Any])
        #expect(keychain["appleIDPassword"] == nil)
        #expect(keychain["appleIDXcodeToken"] as? String == "token")
        #expect(keychain["signingCertificate"] as? Data == Data("p12".utf8))
        #expect((note["defaults"] as? [String: Any])?["activeAppsLimit"] as? Int == 3)
        #expect(keychain["identifier"] as? String == "identifier")
        #expect(PropertyListSerialization.propertyList(note, isValidFor: .binary))
        // iLoader X's own isn't one it could use, so there's nothing without.
        #expect(StoreSignIn.note(for: store(.sideStore, takesToken: true), signIn: signIn,
                                 own: nil, password: "secret", udid: "udid", ios: "27.0") == nil)
    }

    @Test("The sign-in made for the store is read as rust-core writes it")
    func ownSignIn() throws {
        let json = #"{"server":"https://a","adsid":"x","token":"t","token_expires":1800000000,"anisette_identifier":"i","anisette_adi_pb":"p"}"#
        let own = try JSONDecoder().decode(StoreSignIn.Own.self, from: Data(json.utf8))
        #expect(own.isWhole)
        #expect(own.token_expires == 1_800_000_000)
        let empty = try JSONDecoder().decode(StoreSignIn.Own.self, from: Data(json.replacingOccurrences(of: #""t""#, with: #""""#).utf8))
        #expect(!empty.isWhole)
    }

    @Test("Only a plain Account.sideconf goes: an encrypted one is the user's export")
    func oldAccountFile() {
        #expect(StoreSignIn.isPlainAccountFile(Data(#"{"version":"2.0","email":"a@b.c"}"#.utf8)))
        #expect(!StoreSignIn.isPlainAccountFile(Data([0x53, 0x61, 0x6C, 0x74, 0x00, 0xFF])))
        #expect(!StoreSignIn.isPlainAccountFile(Data()))
    }

    @Test("Answers about the account end the store's sign-in, others go on to the next server")
    func endingFailures() {
        #expect(Engine.endsStoreSignIn("login failed: -20101"))
        #expect(!Engine.endsStoreSignIn("anisette provider: timed out"))
    }

    @Test("A store that signs in with the password gets nothing without it")
    func passwordStores() throws {
        let alt = store(.altStore, takesToken: false)
        #expect(StoreSignIn.note(for: alt, signIn: signIn, own: own, password: nil, udid: nil, ios: nil) == nil)
        let note = try #require(StoreSignIn.note(for: alt, signIn: signIn, own: nil, password: "secret", udid: nil, ios: nil))
        let keychain = try #require(note["keychain"] as? [String: Any])
        #expect(keychain["appleIDPassword"] as? String == "secret")
        #expect(keychain["appleIDXcodeToken"] == nil)
    }

    @Test("The 3-app limit goes by iOS's version")
    func activeApps() {
        #expect(!StoreSignIn.limitsActiveApps(nil))
        #expect(!StoreSignIn.limitsActiveApps("17.6"))
        #expect(!StoreSignIn.limitsActiveApps("18.7.1"))
        #expect(StoreSignIn.limitsActiveApps("18.7.2"))
        #expect(!StoreSignIn.limitsActiveApps("26.0.1"))
        #expect(StoreSignIn.limitsActiveApps("26.0.2"))
        #expect(StoreSignIn.limitsActiveApps("27.3"))
    }

    // MARK: The library

    @Test("The library is in the app, and loads weakly from a store's binary")
    func shipped() throws {
        let library = try #require(Bundle.main.url(forResource: "SignInCourier", withExtension: "bin"))
        #expect(try Data(contentsOf: library).prefix(4) == Data([0xCF, 0xFA, 0xED, 0xFE]))
    }

    /// LiveContainer opens SideStore out of a framework, which dyld then takes
    /// for the app: a library looked for in the app's folder isn't found, and
    /// SideStore opens without it and says nothing.
    @Test("The library lies where the store's own binary looks for it")
    func placed() throws {
        let app = folder.appendingPathComponent("LiveContainer.app"), inside = "Frameworks/SideStoreApp.framework"
        #expect(StoreSignIn.loadPath == "@loader_path/Frameworks/SignInCourier.dylib")
        let binary = app.appendingPathComponent(inside + "/SideStore")
        #expect(StoreSignIn.libraryURL(besides: binary).path
                    == app.path + "/" + inside + "/Frameworks/SignInCourier.dylib")

        let live = try bundle("LiveContainer.app", id: "com.kdt.livecontainer.TEAM", binary: "")
        _ = try bundle("LiveContainer.app/" + inside, id: "com.SideStore.SideStore", binary: "appleIDXcodeToken")
        #expect(!StoreSignIn.isCarried(byAppAt: live.path))
        let store = try #require(StoreSignIn.store(inAppAt: live))
        let place = StoreSignIn.libraryURL(besides: store.executable)
        try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: place)
        #expect(StoreSignIn.isCarried(byAppAt: live.path))
    }

    /// The tables both stores have, as far as the library uses them.
    private func database() throws -> NSPersistentStoreCoordinator {
        func attribute(_ name: String, _ type: NSAttributeType) -> NSAttributeDescription {
            let attribute = NSAttributeDescription()
            attribute.name = name
            attribute.attributeType = type
            attribute.isOptional = true
            return attribute
        }
        let account = NSEntityDescription(), team = NSEntityDescription()
        account.name = "Account"
        account.managedObjectClassName = "NSManagedObject"
        team.name = "Team"
        team.managedObjectClassName = "NSManagedObject"
        let owner = NSRelationshipDescription(), teams = NSRelationshipDescription()
        owner.name = "account"
        owner.destinationEntity = account
        owner.maxCount = 1
        owner.isOptional = true
        teams.name = "teams"
        teams.destinationEntity = team
        teams.maxCount = 0
        teams.isOptional = true
        owner.inverseRelationship = teams
        teams.inverseRelationship = owner
        account.properties = ["appleID", "firstName", "lastName", "identifier"].map { attribute($0, .stringAttributeType) }
            + [attribute("isActiveAccount", .booleanAttributeType), teams]
        team.properties = ["identifier", "name"].map { attribute($0, .stringAttributeType) }
            + [attribute("type", .integer16AttributeType), attribute("isActiveTeam", .booleanAttributeType), owner]
        let model = NSManagedObjectModel()
        model.entities = [account, team]
        return NSPersistentStoreCoordinator(managedObjectModel: model)
    }

    private func writeNote(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> URL {
        var note = try #require(StoreSignIn.note(for: store(.sideStore, takesToken: true), signIn: signIn,
                                                 own: own, password: nil, udid: "udid", ios: "27.0"))
        change(&note)
        let url = folder.appendingPathComponent("signin-courier.plist")
        try PropertyListSerialization.data(fromPropertyList: note, format: .binary, options: 0).write(to: url)
        return url
    }

    /// A Keychain in memory.
    private final class Keychain {
        var items: [String: Data] = [:]
        var refuses = false
    }

    private func deliver(_ note: URL, _ keychain: Keychain, _ defaults: UserDefaults) -> Bool {
        SICDeliver(note.path, defaults, { service, key in
            keychain.items["\(service ?? "")/\(key ?? "")"]
        }, { service, key, value in
            if keychain.refuses { return false }
            keychain.items["\(service ?? "")/\(key ?? "")"] = value
            return true
        })
    }

    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "store-signin-\(UUID().uuidString)"))
    }

    @Test("The note moves into the Keychain and the database, and is deleted")
    func delivers() async throws {
        let keychain = Keychain(), defaults = try defaults()
        let note = try writeNote()
        #expect(deliver(note, keychain, defaults))
        #expect(keychain.items["com.SideStore.SideStore/appleIDXcodeToken"] == Data("token".utf8))
        #expect(keychain.items["com.SideStore.SideStore/appleIDPassword"] == nil)
        #expect(defaults.bool(forKey: "isDeviceRegistered"))
        // Or the store signs itself out at its first launch.
        #expect(defaults.object(forKey: "firstLaunch") is Date)
        #expect(defaults.integer(forKey: "SideStore.maintenanceCounter") == 2)
        // No secret stays in the file while the database isn't open yet.
        let left = try #require(PropertyListSerialization.propertyList(
            from: Data(contentsOf: note), format: nil) as? [String: Any])
        #expect(left["keychain"] == nil)

        let coordinator = try database()
        // Another account was the active one.
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        try await context.perform {
            let other = NSEntityDescription.insertNewObject(forEntityName: "Account", into: context)
            other.setValue("someone else", forKey: "identifier")
            other.setValue(true, forKey: "isActiveAccount")
            try context.save()
        }
        for _ in 0..<100 where FileManager.default.fileExists(atPath: note.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(!FileManager.default.fileExists(atPath: note.path))
        let found = try await context.perform { () -> [String] in
            context.reset()
            let accounts = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Account"))
            let teams = try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Team"))
            let owner = teams.first?.value(forKey: "account") as? NSManagedObject
            return accounts.filter { $0.value(forKey: "isActiveAccount") as? Bool == true }
                .compactMap { $0.value(forKey: "appleID") as? String }
                + teams.filter { $0.value(forKey: "isActiveTeam") as? Bool == true }
                .compactMap { $0.value(forKey: "identifier") as? String }
                + [owner?.value(forKey: "identifier") as? String ?? "no owner"]
        }
        #expect(found == ["someone@example.com", "TEAM123456", "person"])
    }

    @Test("A store that signs itself out as it starts is signed in again")
    func signedOutAtLaunch() async throws {
        let keychain = Keychain()
        #expect(deliver(try writeNote(), keychain, try defaults()))
        await MainActor.run { keychain.items = [:] }
        var token: Data?
        for _ in 0..<50 {
            token = await MainActor.run { keychain.items["com.SideStore.SideStore/appleIDXcodeToken"] }
            if token != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(token == Data("token".utf8))
    }

    @Test("A store that asks for the Apple ID keeps the settings it was given, and nothing else is touched")
    func keepsSettings() async throws {
        let keychain = Keychain(), defaults = try defaults()
        let given = ["customAnisetteClientInfo": SideStoreAnisetteHandoff.clientInfo,
                     "customAnisetteUserAgent": SideStoreAnisetteHandoff.userAgent,
                     "customAnisetteSerialNumber": SideStoreAnisetteHandoff.serialNumber]
        given.forEach { defaults.set($1, forKey: $0) }
        let note = folder.appendingPathComponent("settings.plist")
        try PropertyListSerialization.data(fromPropertyList: StoreSignIn.settingsNote(), format: .binary, options: 0)
            .write(to: note)
        #expect(deliver(note, keychain, defaults))
        #expect(keychain.items.isEmpty)
        // It signs itself out as ever, and does all its clean-up.
        #expect(defaults.object(forKey: "firstLaunch") == nil)
        #expect(defaults.object(forKey: "SideStore.maintenanceCounter") == nil)
        given.keys.forEach { defaults.removeObject(forKey: $0) }
        for _ in 0..<50 where defaults.string(forKey: "customAnisetteSerialNumber") == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        for (key, value) in given { #expect(defaults.string(forKey: key) == value) }

        let old = StoreSignIn.settingsNote(now: Date(timeIntervalSinceNow: -400 * 86_400))
        try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0).write(to: note)
        #expect(!deliver(note, keychain, defaults))
        #expect(!FileManager.default.fileExists(atPath: note.path))
    }

    @Test("What the store has done already isn't done again, and the token's client info stays")
    func startsOver() async throws {
        let keychain = Keychain(), defaults = try defaults()
        let before = Date(timeIntervalSince1970: 1)
        defaults.set(before, forKey: "firstLaunch")
        defaults.set(7, forKey: "SideStore.maintenanceCounter")
        defaults.set("a Mac", forKey: "customAnisetteClientInfo")
        #expect(deliver(try writeNote(), keychain, defaults))
        #expect(defaults.object(forKey: "firstLaunch") as? Date == before)
        #expect(defaults.integer(forKey: "SideStore.maintenanceCounter") == 7)
        // As SideStore's sixth pass does.
        defaults.removeObject(forKey: "customAnisetteClientInfo")
        for _ in 0..<50 where defaults.string(forKey: "customAnisetteClientInfo") == nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(defaults.string(forKey: "customAnisetteClientInfo") == "a Mac")
    }

    @Test("A store signed in with another Apple ID is left as it is")
    func otherAccount() throws {
        let keychain = Keychain()
        keychain.items["com.SideStore.SideStore/appleIDEmailAddress"] = Data("other@example.com".utf8)
        let note = try writeNote()
        #expect(!deliver(note, keychain, try defaults()))
        #expect(keychain.items.count == 1)
        #expect(!FileManager.default.fileExists(atPath: note.path))
    }

    @Test("An old note, or one it doesn't know, is thrown away unread")
    func stale() throws {
        for change: (inout [String: Any]) -> Void in [
            { $0["until"] = Date(timeIntervalSinceNow: -1) }, { $0["format"] = 2 }, { $0["team"] = nil },
        ] {
            let keychain = Keychain()
            let note = try writeNote(change)
            #expect(!deliver(note, keychain, try defaults()))
            #expect(keychain.items.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: note.path))
        }
    }

    @Test("While the Keychain refuses, the note waits for the next launch")
    func locked() throws {
        let keychain = Keychain()
        keychain.refuses = true
        let note = try writeNote()
        #expect(!deliver(note, keychain, try defaults()))
        #expect(FileManager.default.fileExists(atPath: note.path))
    }
}
