import SwiftUI

@main
struct AommACaptureVisionApp: App {
    @State private var model = AppModel()

    init() {
        LiveMeshComponent.registerComponent()
        AommAObjectComponent.registerComponent()
        PlacementHandleComponent.registerComponent()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 560, height: 760)

        ImmersiveSpace(id: AppModel.immersiveSpaceID) {
            ImmersiveView()
                .environment(model)
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
    }
}
