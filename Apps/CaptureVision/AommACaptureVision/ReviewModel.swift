import ARKit
import CaptureKit
import Observation
import RealityKit
import UIKit

/// Marks the entity of one AommA object, for gestures and selection.
struct AommAObjectComponent: Component {
    var objectId: String
}

/// Marks the handle that drags and turns the whole scan during placement.
struct PlacementHandleComponent: Component {}

/// Loads AommA's result for a scan, aligns it to the room, and records the
/// wearer's edits and judgments as a review.
///
/// Every entity of the scan (its mesh, shown as a ghost, and AommA's objects)
/// hangs under `scanRoot`, whose transform is the scan's world frame in the
/// headset's: `headsetFromScan`. Aligning only ever changes that transform.
@MainActor
@Observable
final class ReviewModel {
    enum Stage: Equatable {
        case choosing
        case loading(String)
        case aligning
        case reviewing
    }

    struct ObjectState: Identifiable {
        var object: AommAResult.Object
        var entity: Entity
        var review: ObjectReview
        var originalTransform: Transform
        var id: String { object.objectId }
        var title: String { object.label ?? String(object.primPath.split(separator: "/").last ?? "") }
    }

    private(set) var stage = Stage.choosing
    var errorMessage: String?
    private(set) var scans: [AommAClient.RemoteScan] = []
    private(set) var isRefreshing = false
    /// The scan whose runs are listed for choosing, and those runs (newest first).
    private(set) var chosenScan: AommAClient.RemoteScan?
    private(set) var runs: [AommAClient.RemoteRun] = []

    private(set) var scanName: String?
    private(set) var result: AommAResult?

    // MARK: Alignment state

    private(set) var headsetFromScan = YawTransform.identity {
        didSet { scanRoot.transform = Transform(matrix: headsetFromScan.matrix) }
    }
    private(set) var report: AlignmentReport?
    /// "auto" or "manual".
    private(set) var placement = "manual"
    /// Fit only to the room the wearer is in, for multi-room scans that disagree between rooms.
    var currentRoomOnly = false
    /// What is being computed, or nil.
    private(set) var busy: String?
    private(set) var placementMessage: String?
    private(set) var scanFloor: Float?
    /// True when the alignment came back from a saved world anchor.
    private(set) var restoredFromAnchor = false

    // MARK: Entities

    /// Added to the immersive space's content.
    let root = Entity()
    let scanRoot = Entity()
    private let ghost = Entity()
    private var aommaRoot: Entity?
    let handle: ModelEntity
    private let measureRoot = Entity()

    // MARK: Review state

    private(set) var objects: [ObjectState] = []
    var selectedObjectID: String?
    var reviewNote = ""
    var showsScanMesh = true { didSet { ghost.isEnabled = showsScanMesh } }
    var showsObjects = true { didSet { aommaRoot?.isEnabled = showsObjects } }
    var showsHeatMap = false { didSet { applyTints() } }
    var isMeasuring = false {
        didSet {
            session.wantsMeshCollision = isMeasuring
            if !isMeasuring { clearMeasurement() }
        }
    }
    private(set) var measuredDistance: Float?
    private var measurePoints: [SIMD3<Float>] = []
    private var originalMaterials: [ObjectIdentifier: [any RealityKit.Material]] = [:]
    private(set) var sentReview: String?

    private var scanStructure = SurfaceSamples()
    private let session: SpatialSession
    private let store = AlignmentStore()

    init(session: SpatialSession) {
        self.session = session
        var handleMaterial = UnlitMaterial(color: .systemOrange)
        handleMaterial.blending = .transparent(opacity: 0.9)
        handle = ModelEntity(mesh: .generateSphere(radius: 0.06), materials: [handleMaterial])
        handle.components.set(PlacementHandleComponent())
        handle.components.set(InputTargetComponent())
        handle.components.set(CollisionComponent(shapes: [.generateSphere(radius: 0.08)]))
        handle.components.set(HoverEffectComponent())
        handle.isEnabled = false
        root.addChild(scanRoot)
        root.addChild(handle)
        root.addChild(measureRoot)
        scanRoot.addChild(ghost)
    }

    var selectedObject: ObjectState? { objects.first { $0.id == selectedObjectID } }

    // MARK: Choosing and loading

    func refreshScans(client: AommAClient) async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            scans = try await client.scans().sorted { ($0.created ?? "") > ($1.created ?? "") }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Lists the scan's runs that have a result, for the person to choose one.
    func chooseRun(of scan: AommAClient.RemoteScan, client: AommAClient) async {
        chosenScan = scan
        runs = []
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            runs = try await client.runs(scan: scan.scan)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Back from a scan's runs to the list of scans.
    func backToScans() {
        chosenScan = nil
        runs = []
    }

    /// Downloads the chosen run's result and the scan's mesh (cached), builds the entities,
    /// and restores a saved alignment if there is one. Needs the immersive space open.
    func load(_ scan: AommAClient.RemoteScan, run: AommAClient.RemoteRun, client: AommAClient) async {
        unload()
        scanName = scan.scan
        do {
            stage = .loading("Fetching AommA's result")
            let result = try await client.result(scan: scan.scan, run: run.run)
            self.result = result

            let cache = URL.cachesDirectory.appending(path: "Scans").appending(path: scan.scan)
            let sceneURL = cache.appending(path: "runs").appending(path: result.runId).appending(path: result.scene)
            if !FileManager.default.fileExists(atPath: sceneURL.path(percentEncoded: false)) {
                stage = .loading("Downloading the scene")
                try await client.downloadResultFile(scan: scan.scan, run: result.runId, path: result.scene, to: sceneURL)
            }
            let meshURL = cache.appending(path: "mesh.usda")
            if !FileManager.default.fileExists(atPath: meshURL.path(percentEncoded: false)) {
                stage = .loading("Downloading the scan mesh")
                try await client.downloadScanFile(scan: scan.scan, path: "mesh.usda", to: meshURL)
            }

            stage = .loading("Reading the scan mesh")
            let chunks = try await Task.detached { try MeshUSDReader.read(meshURL) }.value
            let samples = await Task.detached { SurfaceSamples(chunks: chunks, spacing: 0.03) }.value
            scanStructure = samples.structure
            scanFloor = FloorEstimate.height(of: samples)
            buildGhost(chunks)

            stage = .loading("Loading the scene")
            let scene = try await Entity(contentsOf: sceneURL)
            aommaRoot = scene
            scanRoot.addChild(scene)
            setUpObjects(result.objects, in: scene)

            if !restoreSavedAlignment() {
                placeInFront()
                stage = .aligning
            }
        } catch {
            errorMessage = error.localizedDescription
            unload()
        }
    }

    func unload() {
        session.onWorldAnchor = nil
        aommaRoot?.removeFromParent()
        aommaRoot = nil
        ghost.children.removeAll()
        objects = []
        selectedObjectID = nil
        originalMaterials = [:]
        clearMeasurement()
        isMeasuring = false
        showsHeatMap = false
        report = nil
        result = nil
        scanName = nil
        restoredFromAnchor = false
        placementMessage = nil
        sentReview = nil
        reviewNote = ""
        handle.isEnabled = false
        stage = .choosing
    }

    private func buildGhost(_ chunks: [MeshChunk]) {
        var material = UnlitMaterial(color: UIColor.white.withAlphaComponent(0.35))
        material.blending = .transparent(opacity: 0.35)
        for chunk in chunks where !chunk.indices.isEmpty {
            guard let mesh = try? chunk.meshResource() else { continue }
            ghost.addChild(ModelEntity(mesh: mesh, materials: [material]))
        }
        ghost.isEnabled = showsScanMesh
    }

    private func setUpObjects(_ list: [AommAResult.Object], in scene: Entity) {
        var states: [ObjectState] = []
        for object in list {
            guard let entity = Self.entity(forPrimPath: object.primPath, in: scene) else { continue }
            entity.components.set(AommAObjectComponent(objectId: object.objectId))
            entity.components.set(InputTargetComponent())
            entity.components.set(HoverEffectComponent())
            entity.generateCollisionShapes(recursive: true)
            states.append(ObjectState(
                object: object,
                entity: entity,
                review: ObjectReview(objectId: object.objectId, primPath: object.primPath),
                originalTransform: entity.transform
            ))
        }
        objects = states
        if states.count < list.count {
            placementMessage = "\(list.count - states.count) of \(list.count) objects were not found in the scene by prim name"
        }
    }

    /// The entity for a prim path. RealityKit names entities after prims but may wrap
    /// the file in an extra root, so this matches the last name and prefers the
    /// candidate whose ancestors carry the path's other names in order.
    static func entity(forPrimPath path: String, in root: Entity) -> Entity? {
        let names = path.split(separator: "/").map(String.init)
        guard let last = names.last else { return nil }
        var candidates: [Entity] = []
        var stack = [root]
        while let entity = stack.popLast() {
            if entity.name == last { candidates.append(entity) }
            stack.append(contentsOf: entity.children)
        }
        func score(_ entity: Entity) -> Int {
            var remaining = Array(names.dropLast())
            var ancestor = entity.parent
            var matched = 0
            while let current = ancestor, !remaining.isEmpty {
                if current.name == remaining.last {
                    remaining.removeLast()
                    matched += 1
                }
                ancestor = current.parent
            }
            return matched
        }
        return candidates.max { score($0) < score($1) }
    }

    // MARK: Alignment

    /// Headset floor minus scan floor: the vertical part of `headsetFromScan`.
    private func verticalOffset() -> Float {
        let headsetFloor = session.floorHeight() ?? ((session.headPose()?.position.y ?? 1.6) - 1.6)
        return headsetFloor - (scanFloor ?? 0)
    }

    /// A starting placement: the scan's middle under the wearer, its floor on the floor,
    /// and the handle in front of them.
    func placeInFront() {
        placement = "manual"
        report = nil
        let points = scanStructure.points
        let middle = points.isEmpty ? .zero : points.reduce(SIMD3<Float>.zero, +) / Float(points.count)
        let head = session.headPose()?.position ?? [0, 1.6, 0]
        let turn = YawTransform(yaw: headsetFromScan.yaw, translation: .zero)
        var translation = SIMD3(head.x, 0, head.z) - turn.rotate(SIMD3(middle.x, 0, middle.z))
        translation.y = verticalOffset()
        headsetFromScan = YawTransform(yaw: headsetFromScan.yaw, translation: translation)
        showHandle()
    }

    /// Puts the placement handle a metre in front of the wearer, at chest height.
    func showHandle() {
        guard let pose = session.headPose() else {
            handle.position = [0, 1.2, -1]
            handle.isEnabled = true
            return
        }
        var forward = -SIMD3(pose.columns.2.x, 0, pose.columns.2.z)
        forward = simd_length(forward) > 0.01 ? simd_normalize(forward) : [0, 0, -1]
        handle.position = pose.position + forward + [0, -0.4, 0]
        handle.isEnabled = true
    }

    /// Moves the scan horizontally by `delta` (world space) from `start`.
    func moveScan(from start: YawTransform, by delta: SIMD3<Float>) {
        headsetFromScan = YawTransform(yaw: start.yaw, translation: start.translation + SIMD3(delta.x, 0, delta.z))
        report = nil
        placement = "manual"
    }

    /// Turns the scan by `angle` about a vertical axis through `pivot` (world space), from `start`.
    func turnScan(from start: YawTransform, by angle: Float, about pivot: SIMD3<Float>) {
        let turn = YawTransform(yaw: angle, translation: .zero)
        let flatPivot = SIMD3(pivot.x, 0, pivot.z)
        let moved = turn.rotate(start.translation - flatPivot) + flatPivot
        headsetFromScan = YawTransform(yaw: start.yaw + angle, translation: SIMD3(moved.x, start.translation.y, moved.z))
        report = nil
        placement = "manual"
    }

    /// Small steps from the window, for when the hands are tired.
    func nudge(degrees: Float = 0, forward metres: Float = 0) {
        let pivot = handle.isEnabled ? handle.position(relativeTo: nil) : (session.headPose()?.position ?? .zero)
        if degrees != 0 {
            turnScan(from: headsetFromScan, by: degrees * .pi / 180, about: pivot)
        }
        if metres != 0, let pose = session.headPose() {
            var forward = -SIMD3(pose.columns.2.x, 0, pose.columns.2.z)
            forward = simd_length(forward) > 0.01 ? simd_normalize(forward) : [0, 0, -1]
            moveScan(from: headsetFromScan, by: forward * metres)
        }
    }

    /// The live mesh's structure points, thinned, in world space.
    private func liveSamples() -> SurfaceSamples {
        SurfaceSamples(chunks: session.liveChunks(currentRoomOnly: currentRoomOnly), spacing: 0.05).structure
    }

    /// Finds a rough placement from the walls seen so far, then refines it.
    func autoPlace() async {
        guard scanFloor != nil else {
            placementMessage = "The scan's floor wasn't found, so it can't be placed automatically: place it by hand"
            return
        }
        busy = "Searching for the placement"
        defer { busy = nil }
        let live = liveSamples()
        let source = live.vertical.points
        let target = scanStructure.vertical.points
        // Source is world, target is scan: world → scan, so the vertical offset is scan floor − headset floor.
        let offset = -verticalOffset()
        guard let found = await Task.detached(operation: { CoarseAligner.search(source: source, target: target, verticalOffset: offset) }).value else {
            placementMessage = "Too few walls seen yet: look around the room, then try again"
            return
        }
        guard found.isConfident else {
            placementMessage = String(format: "No clear placement (best %.0f%%, next %.0f%%): the room may be symmetric or barely seen. Place it by hand, then Refine.", found.score * 100, found.runnerUpScore * 100)
            return
        }
        headsetFromScan = found.transform.inverse
        placement = "auto"
        placementMessage = nil
        await refine()
        placement = "auto"
    }

    /// Point-to-plane ICP from the live mesh to the scan, from the current placement.
    func refine() async {
        busy = "Refining"
        defer { busy = nil }
        var live = liveSamples().points
        if live.count > 15000 {
            live.shuffle()
            live = Array(live.prefix(15000))
        }
        let target = scanStructure
        let initial = headsetFromScan.inverse
        let fit = await Task.detached { YawICP.refine(source: live, target: target, initial: initial) }.value
        headsetFromScan = fit.transform.inverse
        report = fit.report
        placementMessage = fit.report.rejection
    }

    var canAccept: Bool { report?.rejection == nil && report != nil && busy == nil }

    /// Saves the alignment against a new world anchor and moves on to reviewing.
    func accept() async {
        guard canAccept, let report, let scanName else { return }
        let head = session.headPose()?.position ?? .zero
        let floorY = headsetFromScan.translation.y + (scanFloor ?? 0)
        var anchorWorld = matrix_identity_float4x4
        anchorWorld.columns.3 = SIMD4(head.x, floorY, head.z, 1)
        var saved = store.load()
        if let previous = saved[scanName] {
            await session.removeWorldAnchor(previous.worldAnchorID)
        }
        do {
            let id = try await session.addWorldAnchor(anchorWorld)
            saved[scanName] = SavedAlignment(
                worldAnchorID: id,
                anchorFromScan: flatten(anchorWorld.inverse * headsetFromScan.matrix),
                report: report,
                placement: placement,
                scope: currentRoomOnly ? "room" : "whole",
                accepted: .now
            )
            try store.save(saved)
        } catch {
            // Still usable now; it just won't come back next launch.
            errorMessage = "The alignment works now but could not be saved: \(error.localizedDescription)"
        }
        handle.isEnabled = false
        stage = .reviewing
    }

    func realign() {
        restoredFromAnchor = false
        isMeasuring = false
        stage = .aligning
        showHandle()
    }

    /// Applies a saved alignment when its world anchor is (or becomes) tracked.
    private func restoreSavedAlignment() -> Bool {
        guard let scanName, let saved = store.load()[scanName], let anchorFromScan = matrix(fromFlat: saved.anchorFromScan) else { return false }
        let apply: (WorldAnchor) -> Void = { [weak self] anchor in
            guard let self, anchor.id == saved.worldAnchorID, anchor.isTracked else { return }
            self.headsetFromScan = YawTransform(anchor.originFromAnchorTransform * anchorFromScan)
            self.report = saved.report
            self.placement = saved.placement
            self.currentRoomOnly = saved.scope == "room"
            self.restoredFromAnchor = true
            if self.stage != .reviewing {
                self.handle.isEnabled = false
                self.stage = .reviewing
            }
        }
        session.onWorldAnchor = { anchor, event in
            if event != .removed { apply(anchor) }
        }
        Task {
            for anchor in await session.worldAnchors() { apply(anchor) }
            // Not relocalized yet: align by hand meanwhile; a later anchor update still restores it.
            if !restoredFromAnchor, stage == .loading("Loading the scene") {
                placeInFront()
                placementMessage = "A saved alignment exists; it will apply once the headset recognises this place"
                stage = .aligning
            }
        }
        return true
    }

    // MARK: Editing

    func object(for entity: Entity) -> ObjectState? {
        var current: Entity? = entity
        while let e = current {
            if let component = e.components[AommAObjectComponent.self] {
                return objects.first { $0.id == component.objectId }
            }
            current = e.parent
        }
        return nil
    }

    /// Records an object's transform after a move or turn.
    func recordMove(_ id: String) {
        guard let index = objects.firstIndex(where: { $0.id == id }) else { return }
        let entity = objects[index].entity
        objects[index].review.parentFromObject = flatten(entity.transform.matrix)
        objects[index].review.scanFromObject = flatten(entity.transformMatrix(relativeTo: scanRoot))
    }

    func resetPosition(_ id: String) {
        guard let index = objects.firstIndex(where: { $0.id == id }) else { return }
        objects[index].entity.transform = objects[index].originalTransform
        objects[index].review.parentFromObject = nil
        objects[index].review.scanFromObject = nil
    }

    func setDeleted(_ id: String, _ deleted: Bool) {
        guard let index = objects.firstIndex(where: { $0.id == id }) else { return }
        objects[index].review.deleted = deleted
        objects[index].entity.isEnabled = !deleted
    }

    func setJudgment(_ id: String, _ judgment: Judgment) {
        guard let index = objects.firstIndex(where: { $0.id == id }) else { return }
        objects[index].review.judgment = judgment
    }

    func setNote(_ id: String, _ note: String) {
        guard let index = objects.firstIndex(where: { $0.id == id }) else { return }
        objects[index].review.note = note
    }

    // MARK: Heat map

    /// Measures each object's distance to the live mesh: the median and 90th
    /// percentile, over its vertices, of the distance to the nearest live mesh point
    /// (capped at 15 cm). Coloured per object when the heat map is on.
    func measureDistances() async {
        busy = "Measuring distances"
        defer { busy = nil }
        let live = session.liveChunks(currentRoomOnly: false).flatMap(\.points)
        let samples = objects.map { Self.worldVertices(of: $0.entity, limit: 3000) }
        let distances = await Task.detached { () -> [ObjectReview.Distance?] in
            let thinned = VoxelGrid.thinned(live, cellSize: 0.02).map { live[$0] }
            let grid = VoxelGrid(points: thinned, cellSize: 0.15)
            return samples.map { points in
                guard !points.isEmpty else { return nil }
                let d = points.map { p in grid.nearest(to: p, within: 0.15).map { $0.distanceSquared.squareRoot() } ?? 0.15 }.sorted()
                return ObjectReview.Distance(median: d[d.count / 2], p90: d[min(d.count - 1, d.count * 9 / 10)])
            }
        }.value
        for index in objects.indices {
            objects[index].review.distance = distances[index]
        }
        applyTints()
    }

    /// World-space vertices of every model under `entity`, evenly subsampled to at most `limit`.
    private static func worldVertices(of entity: Entity, limit: Int) -> [SIMD3<Float>] {
        var points: [SIMD3<Float>] = []
        var stack = [entity]
        while let current = stack.popLast() {
            stack.append(contentsOf: current.children)
            guard current.isEnabled, let model = current.components[ModelComponent.self] else { continue }
            let world = current.transformMatrix(relativeTo: nil)
            let contents = model.mesh.contents
            for instance in contents.instances {
                guard let meshModel = contents.models[instance.model] else { continue }
                let transform = world * instance.transform
                for part in meshModel.parts {
                    points.append(contentsOf: part.positions.elements.map(transform.transformPoint))
                }
            }
        }
        guard points.count > limit else { return points }
        let step = Double(points.count) / Double(limit)
        return (0..<limit).map { points[Int(Double($0) * step)] }
    }

    private func applyTints() {
        for state in objects {
            var stack = [state.entity]
            while let current = stack.popLast() {
                stack.append(contentsOf: current.children)
                guard var model = current.components[ModelComponent.self] else { continue }
                let key = ObjectIdentifier(current)
                if showsHeatMap, let distance = state.review.distance {
                    if originalMaterials[key] == nil { originalMaterials[key] = model.materials }
                    let material = UnlitMaterial(color: Self.colour(for: distance.median))
                    model.materials = Array(repeating: material, count: max(1, model.materials.count))
                    current.components.set(model)
                } else if let original = originalMaterials.removeValue(forKey: key) {
                    model.materials = original
                    current.components.set(model)
                }
            }
        }
    }

    static func colour(for distance: Float) -> UIColor {
        switch distance {
        case ..<0.03: .systemGreen
        case ..<0.08: .systemYellow
        case ..<0.15: .systemOrange
        default: .systemRed
        }
    }

    // MARK: Measuring

    /// Adds a measuring point where a tap landed on the live mesh. Two points give a
    /// distance; a third starts again.
    func addMeasurePoint(_ point: SIMD3<Float>) {
        if measurePoints.count == 2 { clearMeasurement() }
        measurePoints.append(point)
        let dot = ModelEntity(mesh: .generateSphere(radius: 0.01), materials: [UnlitMaterial(color: .systemPink)])
        dot.position = point
        measureRoot.addChild(dot)
        guard measurePoints.count == 2 else { return }
        let (a, b) = (measurePoints[0], measurePoints[1])
        let length = simd_distance(a, b)
        measuredDistance = length
        let line = ModelEntity(mesh: .generateBox(size: [0.004, 0.004, length]), materials: [UnlitMaterial(color: .systemPink)])
        line.look(at: b, from: (a + b) / 2, relativeTo: nil)
        measureRoot.addChild(line)
    }

    private func clearMeasurement() {
        measurePoints = []
        measuredDistance = nil
        measureRoot.children.removeAll()
    }

    // MARK: Sending

    /// Writes `review.json` and `edits.usda` under `Documents/Reviews/` and sends them to AommA.
    func sendReview(client: AommAClient) async {
        guard let scanName, let result else { return }
        busy = "Sending the review"
        defer { busy = nil }
        let review = Review(
            scan: scanName,
            runId: result.runId,
            alignment: report.map {
                Review.Alignment(headsetFromScan: flatten(headsetFromScan.matrix), report: $0, placement: placement, scope: currentRoomOnly ? "room" : "whole")
            },
            objects: objects.map(\.review),
            note: reviewNote
        )
        let folder = URL.documentsDirectory.appending(path: "Reviews").appending(path: "\(scanName)-\(Int(Date.now.timeIntervalSince1970))")
        do {
            try review.write(to: folder)
            sentReview = try await client.sendReview(scan: scanName, folder: folder)
        } catch {
            errorMessage = "The review is saved in Documents/Reviews but was not sent: \(error.localizedDescription)"
        }
    }
}
