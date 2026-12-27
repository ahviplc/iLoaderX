import Foundation
import Testing
@testable import iLoaderX

@Suite("Quick refresh")
struct QuickRefreshTests {

    @Test("What a new profile has to grant: the app's groups and the capabilities it has on")
    func wanted() {
        let signed: [String: Any] = [
            "application-identifier": "T1.com.a.T1",
            "com.apple.developer.team-identifier": "T1",
            "keychain-access-groups": ["T1.*"],
            "get-task-allow": true,
            "com.apple.security.application-groups": ["group.a", "group.b"],
            "com.apple.developer.kernel.increased-memory-limit": true,
            "com.apple.developer.kernel.extended-virtual-addressing": false,
            "com.apple.developer.associated-domains": [String](),
            "com.apple.developer.ubiquity-kvstore-identifier": "T1.com.a",
        ]
        let w = QuickRefresh.wanted(by: signed)
        #expect(w.groups == ["group.a", "group.b"])
        #expect(w.caps == ["com.apple.developer.kernel.increased-memory-limit",
                           "com.apple.developer.ubiquity-kvstore-identifier"])
        let none = QuickRefresh.wanted(by: [:])
        #expect(none.groups.isEmpty && none.caps.isEmpty)
    }

    @Test("The answer says which apps were signed again, and why, one sentence per reason")
    func againLine() {
        #expect(QuickRefresh.againLine([]) == "")
        let line = QuickRefresh.againLine([
            ("SideStore", "it was signed with another certificate"),
            ("Feather", "its App ID had expired"),
            ("LiveContainer", "it was signed with another certificate"),
        ])
        #expect(line == "SideStore, LiveContainer were signed again: it was signed with another certificate. "
                + "Feather was signed again: its App ID had expired.")
    }

    @Test("Quick refresh is on unless turned off")
    func onByDefault() {
        let saved = UserDefaults.standard.object(forKey: QuickRefresh.key)
        defer { UserDefaults.standard.set(saved, forKey: QuickRefresh.key) }
        UserDefaults.standard.removeObject(forKey: QuickRefresh.key)
        #expect(QuickRefresh.isOn)
        UserDefaults.standard.set(false, forKey: QuickRefresh.key)
        #expect(!QuickRefresh.isOn)
    }
}

/// Which apps a new profile can't refresh whatever Apple answers, and the
/// profiles of their own that an app's extensions can have. App IDs and teams
/// are made up.
@Suite("Quick refresh: what's installed")
struct QuickRefreshProfileTests {

    private static let appID = "ABCDE12345.com.example.App.ABCDE12345"
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let certificate = Data([0x30, 0x82, 0x01, 0x0A])

    private static func granted(_ appID: String = QuickRefreshProfileTests.appID) -> [String: Any] {
        ["application-identifier": appID,
         "com.apple.developer.team-identifier": "ABCDE12345",
         "get-task-allow": true,
         "keychain-access-groups": ["ABCDE12345.*"],
         "com.apple.security.application-groups": ["group.com.example.App.ABCDE12345"]]
    }

    /// A profile as misagent hands it back, running out `days` after `now`.
    private func profile(_ uuid: String = "NEW", days: Double = 7,
                         entitlements: [String: Any] = QuickRefreshProfileTests.granted()) throws -> ProvisioningProfile {
        let plist: [String: Any] = [
            "UUID": uuid,
            "AppIDName": "App",
            "TeamName": "Example",
            "ExpirationDate": Self.now.addingTimeInterval(days * 86_400),
            "Entitlements": entitlements,
            "DeveloperCertificates": [Self.certificate],
        ]
        let xml = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        // Wrapped as the CMS blob wraps it.
        return try #require(ProvisioningProfile(data: Data([0x30, 0x80]) + xml + Data([0x00, 0x00])))
    }

    private func installed(version: String? = "1.2", extensions: [ProvisioningProfile] = []) throws -> SideloadedAppStatus {
        var plist: [String: Any] = ["ProfileValidated": true, "CFBundleIdentifier": "com.example.App.ABCDE12345"]
        plist["CFBundleShortVersionString"] = version
        return SideloadedAppStatus(app: try #require(SideloadedApp(plist: plist)),
                                   profiles: [try profile("OLD", days: 2)], extensionProfiles: extensions)
    }

    @Test("A newer IPA is installed; an older one doesn't take an updated app back")
    func versions() throws {
        let app = try installed()
        #expect(QuickRefresh.signsAgain(app, ipaVersion: "1.2") == nil)
        #expect(QuickRefresh.signsAgain(app, ipaVersion: "1.3") != nil)
        #expect(QuickRefresh.signsAgain(app, ipaVersion: "1.1") == nil)
        // Builds of one version can't be told apart by age.
        #expect(QuickRefresh.signsAgain(app, ipaVersion: "1.2-nightly.2") != nil)
        // Without an IPA, or its version, there's nothing newer to bring.
        #expect(QuickRefresh.signsAgain(app, ipaVersion: nil) == nil)
        let unknown = try installed(version: nil)
        #expect(QuickRefresh.signsAgain(unknown, ipaVersion: "1.2") == nil)
    }

    @Test("An app customized since it was installed is signed again")
    func recustomized() throws {
        let app = try installed()
        #expect(QuickRefresh.signsAgain(app, ipaVersion: "1.2", recustomized: true) != nil)
    }

    @Test("Extensions with profiles of their own are signed again, unless those are left over")
    func extensionProfiles() throws {
        let id = Self.granted(Self.appID + ".Widget")
        let withOwn = try installed(extensions: [try profile("EXT", days: 2, entitlements: id)])
        #expect(QuickRefresh.signsAgain(withOwn, ipaVersion: nil) != nil)
        let withLeftOver = try installed(extensions: [try profile("EXT-OLD", days: -3, entitlements: id)])
        #expect(QuickRefresh.signsAgain(withLeftOver, ipaVersion: nil) == nil)
    }

    @Test("Matching gives an app its extensions' profiles, and none of another app's")
    func matchesExtensions() throws {
        let app = try #require(SideloadedApp(plist: [
            "ProfileValidated": true, "CFBundleIdentifier": "com.example.App.ABCDE12345",
            "Entitlements": ["application-identifier": Self.appID]]))
        let own = try profile("APP")
        let widget = try profile("EXT", entitlements: Self.granted(Self.appID + ".Widget"))
        let other = try profile("OTHER", entitlements: Self.granted("ABCDE12345.com.example.Apple.ABCDE12345"))
        let entry = try #require(ProfileMatcher.match(apps: [app], profiles: [own, widget, other]).entries.first)
        #expect(entry.profiles.map(\.uuid) == ["APP"])
        #expect(entry.extensionProfiles.map(\.uuid) == ["EXT"])
    }

    @Test("An extension's profile isn't listed as unused, unless it's left over")
    func unusedProfiles() throws {
        let app = try #require(SideloadedApp(plist: [
            "ProfileValidated": true, "CFBundleIdentifier": "com.example.App.ABCDE12345",
            "Entitlements": ["application-identifier": Self.appID]]))
        let id = Self.granted(Self.appID + ".Widget")
        let own = try profile("APP")
        let widget = try profile("EXT", entitlements: id)
        let leftOver = try profile("EXT-OLD", days: 1, entitlements: id)
        let other = try profile("OTHER", entitlements: Self.granted("ABCDE12345.com.example.Apple.ABCDE12345"))
        let unmatched = ProfileMatcher.match(apps: [app], profiles: [own, widget, leftOver, other]).unmatched
        #expect(Set(unmatched.map(\.uuid)) == ["EXT-OLD", "OTHER"])
    }
}
