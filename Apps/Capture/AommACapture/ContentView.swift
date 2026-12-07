import CaptureKit
import CaptureKitUI
import SwiftUI

struct ContentView: View {
    @State private var model = CaptureModel()
    @State private var isTakingPhoto = false
    @State private var photo: UIImage?
    @State private var isSendingScan = false

    var body: some View {
        if CaptureModel.isSupported {
            ZStack(alignment: .bottom) {
                if let meshView = model.meshView {
                    UIViewHost(view: meshView)
                        .ignoresSafeArea()
                } else {
                    Color.black
                        .ignoresSafeArea()
                    // Until the first scan starts there is no camera view behind the controls.
                    if model.phase == .idle {
                        logo
                    }
                }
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
            .sheet(isPresented: $isSendingScan) { ScanSendView(folder: model.scanFolder) }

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

    /// The app's logo (the app icon's image), centred in the space above the controls.
    private var logo: some View {
        VStack(spacing: 16) {
            Image("Logo")
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220, maxHeight: 220)
                .clipShape(RoundedRectangle(cornerRadius: 44, style: .continuous))
                .accessibilityHidden(true)
            Text("AommA Capture")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Keeps the logo clear of the start-screen controls along the bottom.
        .padding(.bottom, 200)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Text("Mesh anchors: \(model.meshAnchorCount) · Frames: \(model.recordedFrameCount) · Shots: \(model.shotCount)")
                .font(.footnote.monospacedDigit())

            switch model.phase {
            case .idle:
                Button("Start scan") { model.startScan() }
                Toggle("Environment probes at shots (test)", isOn: $model.environmentProbesEnabled)
                    .font(.footnote)
                    .fixedSize()
                if PhotoCamera.isAvailable {
                    Button("Photo for AommA") { isTakingPhoto = true }
                }
            case .scanning:
                if model.isTrackingNormal {
                    if model.isMovingTooFast {
                        Text("Slow down: recording paused")
                            .font(.footnote)
                    }
                    if let hint = model.depthHint {
                        Text(hint)
                            .font(.footnote)
                    }
                    Text("Well measured: \(Int(model.wellMeasuredFraction * 100))% of what's been seen")
                        .font(.footnote.monospacedDigit())
                    if let message = model.shotMessage {
                        Text(message)
                            .font(.footnote)
                    }
                    Text(model.shotGuidance)
                        .font(.footnote)
                    HStack {
                        Picker("Shot role", selection: $model.shotRole) {
                            Text("Input").tag(ShotRole.input)
                            Text("Reference").tag(ShotRole.reference)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 200)
                    }
                    HStack {
                        TextField("Shot label (optional)", text: $model.shotLabel)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                        measuredSquareField
                    }
                    HStack {
                        Button("Test shot") {
                            Task { await model.takeTestShot() }
                        }
                        .disabled(model.isMovingTooFast || model.isTakingShot)
                        Button("Finish scan") {
                            Task { await model.finishScan() }
                        }
                        .disabled(model.isTakingShot)
                    }
                } else {
                    Text(model.meshAnchorCount == 0
                        ? "Starting tracking: move slowly, pointing at textured surfaces"
                        : "Relocalizing: point at an area you already scanned")
                        .font(.footnote)
                    // Lets the user keep what was captured if tracking does not come back.
                    Button("Finish scan") {
                        Task { await model.finishScan() }
                    }
                    .disabled(model.isTakingShot)
                }
            case .processing:
                ProgressView()
            case .review:
                if model.referenceShotCount > 0 {
                    measuredSquareField
                        .onChange(of: model.measuredSquareText) {
                            Task { await model.updateMarkerMeasurement() }
                        }
                }
                if !model.exportURLs.isEmpty {
                    ShareLink("Share USD", items: model.exportURLs)
                    Button("Send scan to AommA") {
                        model.stopSessionIfScanComplete()
                        isSendingScan = true
                    }
                }
                // A finished scan cannot grow, so this is the only way on.
                Button("New scan", action: startNewScan)
            }
        }
        .buttonStyle(.borderedProminent)
        .padding()
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .padding()
    }

    /// One printed square of the marker, measured with a ruler.
    private var measuredSquareField: some View {
        HStack(spacing: 4) {
            Text("Square")
                .font(.footnote)
            TextField("mm", text: $model.measuredSquareText)
                .keyboardType(.decimalPad)
                .textFieldStyle(.roundedBorder)
                .frame(width: 70)
        }
    }

    /// Replaces the model, which gives a new session, scan folder and view.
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
