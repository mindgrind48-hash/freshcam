import SwiftUI

@main
struct FreshCamApp: App {
    @StateObject private var appState = FCAppState()

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(appState)
                .environmentObject(appState.camera)
                .environmentObject(appState.library)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
        }
    }
}
