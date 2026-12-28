import Foundation
import Testing
@testable import iLoaderX

/// What Customize does with an app's extensions and App IDs, and what the
/// install makes of iOS refusing them. Teams and apps are made up.
@Suite("Extensions and App IDs")
struct AppExtensionsTests {

    private static let team = "TEAM123456"

    /// An empty folder of its own, gone after `body`.
    private func inScratch(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppExtensionsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private func plist(_ id: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleName": "App"],
                                           format: .xml, options: 0)
    }

    /// An IPA with three extensions, a Watch app and a plug-in that isn't one.
    private func ipa(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("App.ipa")
        try storedZip([
            ("Payload/App.app/Info.plist", try plist("com.example.app")),
            ("Payload/App.app/PlugIns/Widget.appex/Info.plist", try plist("com.example.app.widget")),
            ("Payload/App.app/PlugIns/Widget.appex/en.lproj/Info.plist", try plist("com.example.app.no")),
            ("Payload/App.app/PlugIns/Share.appex/Info.plist", try plist("org.other.share")),
            ("Payload/App.app/PlugIns/Data.bundle/Info.plist", try plist("com.example.app.data")),
            ("Payload/App.app/Extensions/Control.appex/Info.plist", try plist("com.example.app.control")),
            ("Payload/App.app/Watch/W.app/Info.plist", try plist("com.example.app.watchkitapp")),
        ]).write(to: url)
        return url
    }

    @Test("An IPA's extensions are read as Customize leaves them")
    func bundleIDs() throws {
        try inScratch { dir in
            let ipa = try ipa(in: dir)
            func ids(_ change: (inout IPACustomization) -> Void = { _ in }) -> Set<String> {
                var choices = IPACustomization()
                change(&choices)
                return Set(AppExtensions.bundleIDs(inIPA: ipa, app: "com.example.app", choices: choices))
            }
            #expect(ids() == ["com.example.app.widget", "org.other.share", "com.example.app.control"])
            #expect(ids { $0.leavesOutExtensions = true } == [])
            #expect(ids { $0.removedFiles = ["PlugIns/Widget.appex"] } == ["org.other.share", "com.example.app.control"])
            #expect(ids { $0.bundleID = "com.me.new" } == ["com.me.new.widget", "org.other.share", "com.me.new.control"])
            let contents = try #require(IPAContents.read(ipa))
            #expect(contents.extensions.count == 3)
            #expect(contents.plugIns.count == 4)
            #expect(contents.hasWatchApp)
        }
    }

    @Test("Leaving out the extensions keeps what else is in their folders")
    func leavesOut() throws {
        try inScratch { dir in
            let app = dir.appendingPathComponent("App.app")
            for folder in ["PlugIns/Widget.appex", "PlugIns/Data.bundle", "Extensions/Control.appex"] {
                try FileManager.default.createDirectory(at: app.appendingPathComponent(folder),
                                                        withIntermediateDirectories: true)
            }
            try plist("com.example.app").write(to: app.appendingPathComponent("Info.plist"))
            #expect(AppExtensions.inside(app).count == 2)
            var choices = IPACustomization()
            choices.leavesOutExtensions = true
            let changes = try IPACustomizer.apply(choices, icon: nil, to: app)
            #expect(changes == ["removed 2 extensions"])
            #expect(AppExtensions.inside(app).isEmpty)
            #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent("PlugIns/Data.bundle").path))
        }
    }

    @Test("The choices are saved, and ones saved before they existed still load")
    func saved() throws {
        var choices = IPACustomization()
        #expect(choices.changesNothing)
        choices.appIDPerExtension = true
        choices.appID = ReusedAppID(identifier: "com.example.old", knownTeam: Self.team)
        #expect(!choices.changesNothing)
        let back = try JSONDecoder().decode(IPACustomization.self, from: JSONEncoder().encode(choices))
        #expect(back == choices)
        let old = try JSONDecoder().decode(IPACustomization.self, from: Data(#"{"name": "New", "removedFiles": []}"#.utf8))
        #expect(old.name == "New")
        #expect(!old.leavesOutExtensions && !old.appIDPerExtension && old.appID == nil)
        // Without extensions there's none to give an App ID to.
        choices.leavesOutExtensions = true
        let info = IPALibrary.AppInfo(bundleID: "com.example.app", name: "App", version: "1.0")
        #expect(!choices.resolved(for: info).appIDPerExtension)
    }

    @Test("The install's answer changes that choice and leaves the others")
    func update() throws {
        try inScratch { dir in
            let store = IPACustomizationStore(folder: dir.appendingPathComponent("choices"))
            try store.update(bundleID: "com.example.app") { $0.appIDPerExtension = true }
            #expect(store.load(bundleID: "com.example.app")?.appIDPerExtension == true)
            var named = IPACustomization()
            named.name = "Mine"
            try store.save(named, icon: nil, bundleID: "com.example.app")
            try store.update(bundleID: "com.example.app") { $0.leavesOutExtensions = true }
            let choices = try #require(store.load(bundleID: "com.example.app"))
            #expect(choices.name == "Mine" && choices.leavesOutExtensions && !choices.appIDPerExtension)
        }
    }

    @Test("An App ID is used by its own team only")
    func reusedAppID() {
        let known = ReusedAppID(identifier: "com.example.app", knownTeam: Self.team)
        #expect(known.belongs(to: Self.team) && !known.belongs(to: "OTHER12345") && known.belongs(to: nil))
        // The team it ends with, as sideloading makes them.
        #expect(ReusedAppID(identifier: "com.example.app.OTHER12345", knownTeam: nil).teamID == "OTHER12345")
        #expect(ReusedAppID(identifier: "com.example.calculator", knownTeam: nil).teamID == nil)
    }

    @Test("An app signed as another App ID is found and refreshed by it")
    func refreshedByAppID() {
        let appID = ReusedAppID(identifier: "com.example.old.TEAM123456", knownTeam: Self.team)
        let info = IPALibrary.AppInfo(bundleID: "com.example.app", name: "App", version: "1.0", appID: appID)
        func isInstalled(_ id: String, _ team: String?) -> Bool { OwnIPA.isInstalled(id, from: info, teamID: team) }
        #expect(isInstalled("com.example.old.TEAM123456", Self.team))
        #expect(!isInstalled("com.example.app.TEAM123456", Self.team))
        // Another team signs it with its own.
        #expect(isInstalled("com.example.app.OTHER12345", "OTHER12345"))

        func target(_ id: String, team: String, signedBy appleTeam: String) -> RefreshTarget {
            .of(.init(bundleID: id, team: team), ipaBundleID: "com.example.app", appID: appID, with: nil,
                appleTeam: appleTeam, among: [])
        }
        #expect(target("com.example.old.TEAM123456", team: Self.team, signedBy: Self.team) == .over)
        #expect(target("com.example.app.TEAM123456", team: Self.team, signedBy: Self.team)
                == .beside("com.example.old.TEAM123456"))
        #expect(target("com.example.app.OTHER12345", team: "OTHER12345", signedBy: "OTHER12345") == .over)
    }

    @Test("Only a refusal about signing asks about the extensions")
    func refusals() {
        for raw in ["ApplicationVerificationFailed: Failed to verify code signature of App.app/PlugIns/W.appex",
                    "MismatchedApplicationIdentifierEntitlement", "The provisioning profile isn't valid",
                    "InvalidPluginKitPlugin"] {
            #expect(Engine.isSigningRefusal(raw), "\(raw)")
        }
        for raw in ["This device has reached the maximum number of installed apps using a free developer profile",
                    "Broken pipe", "DeviceOSVersionTooLow"] {
            #expect(!Engine.isSigningRefusal(raw), "\(raw)")
        }
    }

    @Test("LiveContainer is told from its copies")
    func liveContainer() {
        #expect(Engine.isLiveContainer(bundleID: "com.kdt.livecontainer"))
        #expect(Engine.isLiveContainer(bundleID: "com.kdt.livecontainer.TEAM123456"))
        #expect(!Engine.isLiveContainer(bundleID: "com.kdt.LiveContainer2"))
        #expect(!Engine.isLiveContainer(bundleID: "com.example.app"))
    }
}
