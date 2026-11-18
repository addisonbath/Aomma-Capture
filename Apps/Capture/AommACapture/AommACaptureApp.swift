import SwiftUI

@main
struct AommACaptureApp: App {
    init() {
        #if DEBUG
        ImageRotation.selfCheck()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
