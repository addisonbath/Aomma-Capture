import RoomPlan
import SwiftUI

struct ContentView: View {
    @State private var model = CaptureModel()
    @State private var isTakingPhoto = false
    @State private var photo: UIImage?

    var body: some View {
        if RoomCaptureSession.isSupported {
            ZStack(alignment: .bottom) {
                Group {
                    if let meshView = model.meshView {
                        UIViewHost(view: meshView)
                    } else {
                        UIViewHost(view: model.captureView)
                    }
                }
                .ignoresSafeArea()
                controls
            }
            // Auto-lock interrupts the session, which can lose tracking and the mesh.
            .onChange(of: model.phase, initial: true) { _, phase in
                UIApplication.shared.isIdleTimerDisabled = phase != .idle && phase != .review
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                model.recordSessionEvent("memoryWarning")
            }
            .task {
                while !Task.isCancelled {
                    model.refreshSessionStatus()
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .fullScreenCover(isPresented: $isTakingPhoto) {
                PhotoCamera { photo = $0 }
                    .ignoresSafeArea()
            }
            .sheet(item: $photo) { PhotoSendView(photo: $0) }

            .alert("Capture failed", isPresented: errorIsPresented) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        } else {
            ContentUnavailableView(
                "LiDAR required",
                systemImage: "sensor.tag.radiowaves.forward",
                description: Text("Scanning needs an iPhone or iPad with a LiDAR sensor.")
            )
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Text("Rooms: \(model.rooms.count) · Mesh anchors: \(model.meshAnchorCount) · Frames: \(model.recordedFrameCount) · Shots: \(model.shotCount)")
                .font(.footnote.monospacedDigit())

            switch model.phase {
            case .idle:
                Button("Scan room") { model.startRoom() }
                if PhotoCamera.isAvailable {
                    Button("Photo for AommA") { isTakingPhoto = true }
                }
            case .scanningRoom:
                Button("Finish room") { model.finishRoom() }
            case .scanningMesh:
                if model.isTrackingNormal {
                    if model.isMovingTooFast {
                        Text("Slow down: recording paused")
                            .font(.footnote)
                    }
                    if let message = model.shotMessage {
                        Text(message)
                            .font(.footnote)
                    }
                    TextField("Shot label (optional)", text: $model.shotLabel)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 260)
                    HStack {
                        Button("Test shot") {
                            Task { await model.takeTestShot() }
                        }
                        .disabled(model.isMovingTooFast || model.isTakingShot)
                        Button("Finish mesh") {
                            Task { await model.finishMeshPass() }
                        }
                        .disabled(model.isTakingShot)
                    }
                } else {
                    Text("Relocalizing: point at an area you already scanned")
                        .font(.footnote)
                    // Lets the user keep what was captured if tracking does not come back.
                    Button("Finish mesh") {
                        Task { await model.finishMeshPass() }
                    }
                    .disabled(model.isTakingShot)
                }
            case .processing:
                ProgressView()
            case .review:
                if model.meshView == nil {
                    Button("Add another room") { model.startRoom() }
                    Button("Scan mesh") {
                        Task { await model.startMeshPass() }
                    }
                }
                if !model.exportURLs.isEmpty {
                    ShareLink("Share USD", items: model.exportURLs)
                }
                // Once the mesh pass has taken over the session this scan cannot grow, so offer a fresh one.
                if model.meshView != nil {
                    Button("New scan", action: startNewScan)
                }
            }
        }
        .buttonStyle(.borderedProminent)
        .padding()
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .padding()
    }

    /// Replaces the model, which gives a new session, scan folder and room view.
    private func startNewScan() {
        model.arSession.pause()
        model = CaptureModel()
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )
    }
}

private struct UIViewHost<Content: UIView>: UIViewRepresentable {
    let view: Content

    func makeUIView(context: Context) -> Content { view }

    func updateUIView(_ uiView: Content, context: Context) {}
}
