import CaptureKit
import CaptureKitUI
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    var body: some View {
        NavigationStack {
            Group {
                switch model.mode {
                case .home: home
                case .capture: CaptureView(openSpace: openSpace)
                case .review: ReviewView(openSpace: openSpace)
                }
            }
            .toolbar {
                if model.mode != .home {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Home", systemImage: "chevron.backward") {
                            Task { await goHome() }
                        }
                    }
                }
            }
        }
        .alert("Something went wrong", isPresented: errorIsPresented) {
            Button("OK") { clearErrors() }
        } message: {
            Text(model.session.errorMessage ?? model.capture.errorMessage ?? model.review.errorMessage ?? "")
        }
    }

    private var home: some View {
        VStack(spacing: 20) {
            Text("AommA Capture")
                .font(.largeTitle)
            Text("Capture a light scan of this room, or bring AommA's scene for a scan into the room to align, check and correct it.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Capture a scan", systemImage: "cube.transparent") { model.mode = .capture }
            Button("Review an AommA result", systemImage: "checkmark.seal") { model.mode = .review }
            if !SpatialSession.isSupported {
                Text("World sensing isn't available here: the immersive parts need Apple Vision Pro, not the simulator.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(40)
    }

    private func openSpace() async -> Bool {
        if model.isImmersiveSpaceOpen { return true }
        switch await openImmersiveSpace(id: AppModel.immersiveSpaceID) {
        case .opened: return true
        default: return false
        }
    }

    private func goHome() async {
        if model.capture.phase == .recording {
            await model.capture.finish(session: model.session)
        }
        model.review.unload()
        if model.isImmersiveSpaceOpen {
            await dismissImmersiveSpace()
        }
        model.mode = .home
    }

    private var errorIsPresented: Binding<Bool> {
        Binding(
            get: { model.session.errorMessage != nil || model.capture.errorMessage != nil || model.review.errorMessage != nil },
            set: { if !$0 { clearErrors() } }
        )
    }

    private func clearErrors() {
        model.session.errorMessage = nil
        model.capture.errorMessage = nil
        model.review.errorMessage = nil
    }
}

// MARK: - Capture

private struct CaptureView: View {
    let openSpace: () async -> Bool
    @Environment(AppModel.self) private var model
    @State private var isSending = false

    var body: some View {
        let capture = model.capture
        let session = model.session
        Form {
            Section {
                LabeledContent("Mesh chunks", value: "\(capture.phase == .idle ? session.meshAnchors.count : capture.meshCount)")
                LabeledContent("Planes", value: "\(capture.phase == .idle ? session.planeAnchors.count : capture.planeCount)")
                LabeledContent("Rooms", value: "\(session.roomAnchors.count)")
                LabeledContent("Head poses", value: "\(capture.poses.count)")
            } footer: {
                Text("Walk slowly through the room and look at every wall, the floor and the furniture. The wireframe shows what has been mapped. There is no camera or LiDAR depth on Vision Pro, so this scan has the mesh, planes and rooms only.")
            }

            Section {
                switch capture.phase {
                case .idle:
                    Button("Start recording") {
                        Task {
                            guard await openSpace() else { return }
                            model.session.showsLiveMesh = true
                            capture.start(session: session)
                        }
                    }
                case .recording:
                    Button("Finish and save") {
                        Task { await capture.finish(session: session) }
                    }
                case .saving:
                    ProgressView("Saving")
                case .saved:
                    LabeledContent("Saved", value: capture.folder.name)
                    Button("Send scan to AommA") { isSending = true }
                    Button("New scan") { capture.reset() }
                }
            }
        }
        .navigationTitle("Capture")
        .sheet(isPresented: $isSending) { ScanSendView(folder: capture.folder.url) }
    }
}

// MARK: - Review

private struct ReviewView: View {
    let openSpace: () async -> Bool
    @Environment(AppModel.self) private var model
    @AppStorage(AommAClient.addressKey) private var address = AommAClient.defaultAddress

    private var client: AommAClient { AommAClient(baseAddress: address) }

    var body: some View {
        let review = model.review
        Form {
            switch review.stage {
            case .choosing:
                choosing
            case .loading(let step):
                Section { ProgressView(step) }
            case .aligning:
                AligningSections()
            case .reviewing:
                ReviewingSections(client: client)
            }
        }
        .navigationTitle(review.scanName ?? "Review")
    }

    @ViewBuilder
    private var choosing: some View {
        let review = model.review
        Section("AommA server") {
            AddressField(address: $address)
            Button(review.isRefreshing ? "Refreshing…" : review.chosenScan == nil ? "Refresh scans" : "Refresh runs") {
                Task {
                    if let scan = review.chosenScan {
                        await review.chooseRun(of: scan, client: client)
                    } else {
                        await review.refreshScans(client: client)
                    }
                }
            }
            .disabled(review.isRefreshing)
        }
        if let scan = review.chosenScan {
            runsSection(of: scan)
        } else {
            scansSection
        }
    }

    private var scansSection: some View {
        let review = model.review
        return Section {
            if review.scans.isEmpty {
                Text("No scans listed yet. Refresh to ask AommA.").foregroundStyle(.secondary)
            }
            ForEach(review.scans) { scan in
                Button {
                    Task { await review.chooseRun(of: scan, client: client) }
                } label: {
                    VStack(alignment: .leading) {
                        Text(scan.scan)
                        Text([scan.platform, scan.latestRun.map { "newest run \($0)" } ?? "no runs yet"].compactMap { $0 }.joined(separator: " · "))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(scan.latestRun == nil)
            }
        } header: {
            Text("Scans")
        } footer: {
            Text("Pick a scan, then which of its AommA runs to bring into the room.")
        }
        .task { if review.scans.isEmpty { await review.refreshScans(client: client) } }
    }

    private func runsSection(of scan: AommAClient.RemoteScan) -> some View {
        let review = model.review
        return Section {
            Button("All scans", systemImage: "chevron.backward") { review.backToScans() }
            if review.isRefreshing {
                ProgressView("Listing runs")
            } else if review.runs.isEmpty {
                Text("No run of this scan has a result yet.").foregroundStyle(.secondary)
            }
            ForEach(review.runs) { run in
                Button {
                    Task {
                        guard await openSpace() else { return }
                        model.session.showsLiveMesh = false
                        await review.load(scan, run: run, client: client)
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(run.run)
                        Text(Self.runDetail(run))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(scan.scan)
        } footer: {
            Text("Newest first. The object count includes the room's floor and walls.")
        }
    }

    private static func runDetail(_ run: AommAClient.RemoteRun) -> String {
        var parts = ["\(run.objects) object\(run.objects == 1 ? "" : "s")"]
        if let shot = run.shot { parts.append("shot \(shot)") }
        if let created = run.created, let date = try? Date(created, strategy: .iso8601) {
            parts.append(date.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}

private struct AligningSections: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var review = model.review
        Section {
            Text("Line the white scan mesh up with the room. Find it automatically, or drag and turn the orange handle to bring it close (within about 30 cm and 15°), then Refine.")
                .font(.callout)
            Button("Find automatically", systemImage: "wand.and.stars") { Task { await review.autoPlace() } }
            Button("Start again in front of me", systemImage: "arrow.counterclockwise") { review.placeInFront() }
            HStack {
                Button("−5°") { review.nudge(degrees: -5) }
                Button("−1°") { review.nudge(degrees: -1) }
                Button("+1°") { review.nudge(degrees: 1) }
                Button("+5°") { review.nudge(degrees: 5) }
            }
            .buttonStyle(.bordered)
            HStack {
                Button("Back 5 cm") { review.nudge(forward: -0.05) }
                Button("Forward 5 cm") { review.nudge(forward: 0.05) }
            }
            .buttonStyle(.bordered)
        } header: {
            Text("Placement")
        }

        Section {
            Toggle("Current room only", isOn: $review.currentRoomOnly)
            Button("Refine", systemImage: "scope") { Task { await review.refine() } }
            if let busy = review.busy {
                ProgressView(busy)
            }
            if let report = review.report {
                ReportView(report: report)
            }
            if let message = review.placementMessage {
                Text(message).font(.footnote).foregroundStyle(.orange)
            }
            Button("Accept alignment", systemImage: "checkmark") { Task { await review.accept() } }
                .disabled(!review.canAccept)
        } header: {
            Text("Fit")
        } footer: {
            Text("Accepting needs under \(Int(AlignmentReport.maximumRMS * 100)) cm residual and \(Int(AlignmentReport.minimumInlierFraction * 100))% of the live mesh matching. For a multi-room scan whose rooms disagree, fit to the room you are in.")
        }
    }
}

private struct ReportView: View {
    let report: AlignmentReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(format: "Residual %.1f cm · matching %.0f%% · coverage %.0f%%", report.rms * 100, report.inlierFraction * 100, report.coverage * 100))
            Text("\(report.sourcePoints) live points, \(report.iterations) iterations\(report.wellConstrained ? "" : ", not well constrained")")
                .foregroundStyle(.secondary)
        }
        .font(.footnote.monospacedDigit())
    }
}

private struct ReviewingSections: View {
    let client: AommAClient
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var review = model.review
        Section {
            if let report = review.report {
                ReportView(report: report)
            }
            if review.restoredFromAnchor {
                Text("Restored from the saved alignment").font(.footnote).foregroundStyle(.secondary)
            }
            Button("Realign", systemImage: "scope") { review.realign() }
        } header: {
            Text("Alignment (\(review.currentRoomOnly ? "this room" : "whole scan"))")
        }

        Section("Show") {
            Toggle("Scan mesh", isOn: $review.showsScanMesh)
            Toggle("AommA objects", isOn: $review.showsObjects)
            Toggle("Distance colours", isOn: $review.showsHeatMap)
            Button("Measure distances to the room", systemImage: "ruler") { Task { await review.measureDistances() } }
            if let busy = review.busy { ProgressView(busy) }
            Toggle("Measure (tap two points)", isOn: $review.isMeasuring)
            if let distance = review.measuredDistance {
                Text(String(format: "%.1f cm", distance * 100)).font(.title3.monospacedDigit())
            }
        }

        if let selected = review.selectedObject {
            SelectedObjectSection(state: selected)
        }

        Section {
            ForEach(review.objects) { state in
                Button {
                    review.selectedObjectID = state.id
                } label: {
                    HStack {
                        Text(state.title)
                        Spacer()
                        if let distance = state.review.distance {
                            Text(String(format: "%.0f cm", distance.median * 100))
                                .foregroundStyle(Color(ReviewModel.colour(for: distance.median)))
                        }
                        Text(state.review.deleted ? "Deleted" : state.review.judgment.title)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("Objects (\(review.objects.count))")
        } footer: {
            Text("Tap an object in the room to select it. Drag it along the floor or turn it with two hands to correct it.")
        }

        Section("Send") {
            TextField("Note on the whole result (optional)", text: $review.reviewNote, axis: .vertical)
            Button("Send review to AommA", systemImage: "paperplane") { Task { await review.sendReview(client: client) } }
            if let sent = review.sentReview {
                Label("Saved as \(sent)", systemImage: "checkmark.circle")
            }
        }
    }
}

private struct SelectedObjectSection: View {
    let state: ReviewModel.ObjectState
    @Environment(AppModel.self) private var model

    var body: some View {
        let review = model.review
        Section {
            Picker("Judgment", selection: Binding(get: { state.review.judgment }, set: { review.setJudgment(state.id, $0) })) {
                ForEach(Judgment.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            TextField("Note (optional)", text: Binding(get: { state.review.note }, set: { review.setNote(state.id, $0) }))
            if let distance = state.review.distance {
                Text(String(format: "Distance to the room: median %.1f cm, 90%% within %.1f cm", distance.median * 100, distance.p90 * 100))
                    .font(.footnote)
            }
            HStack {
                Button(state.review.deleted ? "Restore" : "Delete", role: state.review.deleted ? nil : .destructive) {
                    review.setDeleted(state.id, !state.review.deleted)
                }
                Button("Reset position") { review.resetPosition(state.id) }
                    .disabled(!state.review.isMoved)
            }
            .buttonStyle(.bordered)
        } header: {
            Text(state.title)
        } footer: {
            Text(state.object.primPath).font(.caption.monospaced())
        }
    }
}
