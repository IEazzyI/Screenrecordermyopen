import SwiftUI

@main
struct ScreenRecorderApp: App {
    @StateObject private var store = RecordingStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}
