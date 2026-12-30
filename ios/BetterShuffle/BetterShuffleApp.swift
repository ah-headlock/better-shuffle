import BackgroundTasks
import SwiftUI

@main
struct BetterShuffleApp: App {
    @Environment(\.scenePhase) private var scenePhase

    static let refreshTaskID = "app.bettershuffle.refresh"

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(ShuffleController.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                Task { await ShuffleController.shared.run(force: false, trigger: "Opened app") }
            case .background:
                Self.scheduleRefresh()
            default:
                break
            }
        }
        // Backup trigger: iOS runs this when it sees fit (often a few times a
        // day, not on a fixed schedule). The car automation is the main one.
        .backgroundTask(.appRefresh(Self.refreshTaskID)) {
            await Self.scheduleRefresh()
            await ShuffleController.shared.run(force: false, trigger: "Background refresh")
        }
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date().addingTimeInterval(60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
