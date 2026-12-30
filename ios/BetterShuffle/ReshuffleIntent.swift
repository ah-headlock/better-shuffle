import AppIntents

/// The action used by the Shortcuts automation ("when the car disconnects").
struct ReshuffleIntent: AppIntent {
    static var title: LocalizedStringResource = "Reshuffle Playlists"
    static var description = IntentDescription(
        "Records what you've listened to and skipped, then reshuffles your Better Shuffle playlists.")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "Reshuffle even if just played", default: true)
    var force: Bool

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let summary = await ShuffleController.shared.run(force: force, trigger: "Shortcut")
        return .result(dialog: "\(summary)")
    }
}

struct BetterShuffleShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ReshuffleIntent(),
            phrases: ["Reshuffle \(.applicationName)", "Reshuffle my \(.applicationName) playlists"],
            shortTitle: "Reshuffle",
            systemImageName: "shuffle"
        )
    }
}
