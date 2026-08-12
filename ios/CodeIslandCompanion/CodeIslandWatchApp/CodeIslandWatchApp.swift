import SwiftUI

@main
struct CrewDeckWatchApp: App {
    @StateObject private var connection = WatchConnection()

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .environmentObject(connection)
        }
    }
}
