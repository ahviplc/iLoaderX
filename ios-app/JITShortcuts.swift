import AppIntents
import Foundation

// MARK: - JIT action
//
// The JIT page as a Shortcuts action: opens an app with JIT on, so one tap on
// a Home Screen shortcut, or an automation, does what the page does. It runs
// in the background like the rest; the app it opens is what comes to the front.

/// An app that can have JIT, as the JIT page lists it: one a debugger can
/// attach to, or one inside LiveContainer.
struct JITAppEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "App with JIT"
    static let defaultQuery = JITAppQuery()

    /// `JITApp.id`: the bundle ID, after "lc:" for an app inside LiveContainer.
    let id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Bundle ID")
    var bundleID: String

    @Property(title: "In LiveContainer")
    var isInLiveContainer: Bool

    init(_ app: JITApp) {
        id = app.id
        name = app.name
        bundleID = app.shownBundleID
        isInLiveContainer = app.guest != nil
    }

    /// Stands in for an app chosen in a shortcut before the device was read
    /// in this run; the action reads it then.
    init(placeholder id: String) {
        self.id = id
        let isGuest = id.hasPrefix(JITApp.guestPrefix)
        let bundleID = isGuest ? String(id.dropFirst(JITApp.guestPrefix.count)) : id
        name = bundleID
        self.bundleID = bundleID
        isInLiveContainer = isGuest
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)",
                              subtitle: isInLiveContainer ? "In LiveContainer" : name == id ? nil : "\(bundleID)",
                              image: DisplayRepresentation.Image(systemName: "bolt.fill"))
    }
}

struct JITAppQuery: EntityQuery {
    @MainActor
    func entities(for identifiers: [JITAppEntity.ID]) async throws -> [JITAppEntity] {
        let known = JITManager.shared.appEntities
        return identifiers.map { id in
            known.first { $0.id == id } ?? JITAppEntity(placeholder: id)
        }
    }

    @MainActor
    func suggestedEntities() async throws -> [JITAppEntity] {
        let manager = JITManager.shared
        do {
            try await Shortcuts.run("List apps for JIT") {
                try await manager.loadForShortcut()
            }
        } catch {
            // The last list read is better than none.
            guard manager.hasLoaded else { throw error }
        }
        return manager.appEntities
    }
}

extension JITManager {
    /// The page's list as Shortcuts entities.
    var appEntities: [JITAppEntity] { (apps + (guests ?? [])).map { JITAppEntity($0) } }
}

/// How JIT stays on, as the menu under an app on the JIT page has it.
enum JITModeOption: String, AppEnum {
    case asSet
    case universal
    case legacy
    case maciOS
    case geode

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "JIT Mode"
    static let caseDisplayRepresentations: [JITModeOption: DisplayRepresentation] = [
        .asSet: "As Set in iLoader X",
        .universal: "Universal",
        .legacy: "Legacy",
        .maciOS: "maciOS",
        .geode: "Geode",
    ]

    /// Nil for what the JIT page has for the app.
    var mode: JITMode? {
        switch self {
        case .asSet:     return nil
        case .universal: return .universal
        case .legacy:    return .legacy
        case .maciOS:    return .maciOS
        case .geode:     return .geode
        }
    }
}

struct EnableJITIntent: AppIntent, ForegroundContinuableIntent {
    static let title: LocalizedStringResource = "Enable JIT"
    static let description = IntentDescription(
        "Opens an app with JIT on, as the JIT page does, with the mode picked for it there or one of its own: an app signed with SideStore or iLoader X, or one inside LiveContainer. A copy already running is quit first, unless iLoader X is keeping its JIT on: then it's only opened. Some apps need iLoader X to stay in the background while they run. Needs Developer Mode, and runs over Loopback.",
        categoryName: "JIT",
        searchKeywords: ["jit", "debug", "stikdebug", "emulator", "open", "launch", "livecontainer"])

    @Parameter(title: "App", requestValueDialog: "Which app?")
    var app: JITAppEntity

    @Parameter(title: "Mode", default: .asSet)
    var mode: JITModeOption

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$app) with JIT") {
            \.$mode
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (id, mode) = (app.id, mode.mode)
        let name = try await Shortcuts.run("Enable JIT") { () -> String in
            if let name = await JITManager.shared.reopenForShortcut(id) { return name }
            try Shortcuts.requireNoInstall()
            try await Shortcuts.ensureTunnel(for: self, opensNew: true)
            // Pairing puts up a code and popups, which only the app shows.
            let engine = Engine.shared
            if engine.otherDevice == nil, !engine.hasPairingFile, Engine.deviceCanSelfPair,
               !Shortcuts.isInForeground {
                try await requestToContinueInForeground(
                    Shortcuts.dialog(L("This iPhone isn't paired yet. Continue in iLoader X to pair it.")))
            }
            return try await JITManager.shared.enableForShortcut(id, mode: mode)
        }
        return .result(dialog: Shortcuts.dialog(L("JIT is on for %@ until it quits.", name)))
    }
}
