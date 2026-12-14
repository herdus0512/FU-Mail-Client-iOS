import FUUI
import SwiftUI

/// FU Mail for iPhone and iPad: a thin client of the Mac's FU Mail API. The mail servers, LLMs,
/// notes, CRM and history stay on the Mac; this shows its conversations and cards.
@main
struct FUMailApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel()
    @AppStorage("appearance") private var appearance: Appearance = .system
    @AppStorage("textSize") private var textSize: TextSize = .standard
    @Environment(\.scenePhase) private var scenePhase

    init() {
        TextSize.styleNavigationTitles()
    }

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(app)
                .fontDesign(.monospaced)
                .appFont(.body)  // text without a style of its own
                .preferredColorScheme(appearance.colorScheme)
                .onChange(of: textSize) { TextSize.styleNavigationTitles() }
        }
        // The connection is open while the app is on screen, Control Center or a notification pulled
        // over it included (inactive), and closed only in the background, where iOS suspends the app
        // anyway (as Android's onStop). Nothing runs in the background.
        .onChange(of: scenePhase, initial: true) { _, phase in
            app.setOnScreen(phase != .background)
        }
    }
}
