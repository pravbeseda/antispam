import AntispamCore
import SwiftUI

@main
enum Main {
    // Not async: SwiftUI's run loop inside an async main would keep main-actor tasks from running.
    static func main() {
        guard CommandLine.arguments.contains(JunkReviewCommand.argument) else { return AntispamApp.main() }
        Task { exit(await JunkReviewCommand.run()) }
        RunLoop.main.run()
    }
}

struct AntispamApp: App {
    var body: some Scene {
        WindowGroup {
            if let settings = SharedSettings() {
                VStack(spacing: 0) {
                    SettingsView(settings: settings)
                    Divider()
                    DecisionsView(settings: settings)
                }
                .frame(minWidth: 760, minHeight: 520)
            } else {
                Text("App Group is unavailable. Build the app signed with your development team.")
                    .padding()
            }
        }
    }
}
