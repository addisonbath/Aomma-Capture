import ARKit
import CaptureKit
import Observation
import QuartzCore
import RealityKit
import UIKit

/// Marks the live mesh's entities, which taps in measure mode land on.
struct LiveMeshComponent: Component {}

/// Owns the one `ARKitSession` and its data providers while the immersive space
/// is open: world tracking (head pose, world anchors), scene reconstruction with
/// classification, plane detection and room tracking. Keeps the latest anchors
/// and draws the live mesh.
///
/// ARKit delivers data only while the app has an immersive space open, and none
/// of these providers runs in the simulator.
@MainActor
@Observable
final class SpatialSession {
    private(set) var isRunning = false
    var errorMessage: String?

    private(set) var meshAnchors: [UUID: MeshAnchor] = [:]
    private(set) var planeAnchors: [UUID: PlaneAnchor] = [:]
    private(set) var roomAnchors: [UUID: RoomAnchor] = [:]
    private(set) var currentRoomID: UUID?

    /// Called on the main actor for every world anchor update, so the review can restore saved alignments.
    var onWorldAnchor: ((WorldAnchor, AnchorUpdate<WorldAnchor>.Event) -> Void)?
    /// Called for every mesh and plane update, so the capture can keep what scrolls out of range.
    var onMeshAnchor: ((MeshAnchor, AnchorUpdate<MeshAnchor>.Event) -> Void)?
    var onPlaneAnchor: ((PlaneAnchor, AnchorUpdate<PlaneAnchor>.Event) -> Void)?

    /// Parent of the live mesh entities, one per mesh anchor, in world space.
    let liveMeshRoot = Entity()
    private var meshEntities: [UUID: ModelEntity] = [:]
    /// Whether the live mesh is drawn as a wireframe (it stays tappable when hidden).
    var showsLiveMesh = true {
        didSet { liveMeshRoot.components.set(OpacityComponent(opacity: showsLiveMesh ? 1 : 0)) }
    }
    /// Whether mesh entities get collision shapes, which measuring needs. Costly, so off otherwise.
    var wantsMeshCollision = false {
        didSet { if wantsMeshCollision { Task { await refreshAllCollisions() } } }
    }
    private var lastCollisionUpdate: [UUID: TimeInterval] = [:]

    private var session: ARKitSession?
    private var worldTracking: WorldTrackingProvider?
    private var tasks: [Task<Void, Never>] = []

    static var isSupported: Bool {
        WorldTrackingProvider.isSupported && SceneReconstructionProvider.isSupported
            && PlaneDetectionProvider.isSupported
    }

    func start() async {
        guard !isRunning else { return }
        guard Self.isSupported else {
            errorMessage = "World sensing isn't available here: run on Apple Vision Pro, not the simulator."
            return
        }
        let session = ARKitSession()
        let status = await session.requestAuthorization(for: [.worldSensing])
        guard status[.worldSensing] == .allowed else {
            errorMessage = "World sensing is not allowed. Turn it on for AommA Capture in Settings › Privacy & Security."
            return
        }

        let world = WorldTrackingProvider()
        let scene = SceneReconstructionProvider(modes: [.classification])
        let planes = PlaneDetectionProvider(alignments: [.horizontal, .vertical])
        var providers: [any DataProvider] = [world, scene, planes]
        let rooms = RoomTrackingProvider.isSupported ? RoomTrackingProvider() : nil
        if let rooms { providers.append(rooms) }
        do {
            try await session.run(providers)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        self.session = session
        worldTracking = world
        isRunning = true
        liveMeshRoot.components.set(OpacityComponent(opacity: showsLiveMesh ? 1 : 0))

        tasks.append(Task { [weak self] in
            for await update in scene.anchorUpdates { self?.apply(update) }
        })
        tasks.append(Task { [weak self] in
            for await update in planes.anchorUpdates { self?.apply(update) }
        })
        tasks.append(Task { [weak self] in
            for await update in world.anchorUpdates { self?.onWorldAnchor?(update.anchor, update.event) }
        })
        if let rooms {
            tasks.append(Task { [weak self] in
                for await update in rooms.anchorUpdates { self?.apply(update) }
            })
        }
        tasks.append(Task { [weak self] in
            for await event in session.events {
                if case .dataProviderStateChanged(_, let state, let error?) = event, state == .stopped {
                    self?.errorMessage = error.localizedDescription
                }
            }
        })
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        session?.stop()
        session = nil
        worldTracking = nil
        isRunning = false
        for entity in meshEntities.values { entity.removeFromParent() }
        meshEntities = [:]
        meshAnchors = [:]
        planeAnchors = [:]
        roomAnchors = [:]
        currentRoomID = nil
    }

    // MARK: Queries

    /// The head's pose now, in world space.
    func headPose() -> simd_float4x4? {
        guard let anchor = worldTracking?.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()), anchor.isTracked else { return nil }
        return anchor.originFromAnchorTransform
    }

    /// The headset's floor height: the height of the largest plane classified as floor.
    func floorHeight() -> Float? {
        planeAnchors.values
            .filter { $0.surfaceClassification == .floor && $0.alignment == .horizontal }
            .max { $0.geometry.extent.width * $0.geometry.extent.height < $1.geometry.extent.width * $1.geometry.extent.height }?
            .originFromAnchorTransform.position.y
    }

    /// The live mesh in world space, optionally only the current room's anchors.
    func liveChunks(currentRoomOnly: Bool) -> [MeshChunk] {
        var anchors = Array(meshAnchors.values)
        if currentRoomOnly, let id = currentRoomID, let room = roomAnchors[id] {
            let inRoom = Set(room.meshAnchorIDs)
            anchors = anchors.filter { inRoom.contains($0.id) }
        }
        return anchors.map { $0.geometry.worldChunk($0.originFromAnchorTransform) }
    }

    // MARK: World anchors

    func addWorldAnchor(_ transform: simd_float4x4) async throws -> UUID {
        guard let worldTracking else { throw CocoaError(.featureUnsupported) }
        let anchor = WorldAnchor(originFromAnchorTransform: transform)
        try await worldTracking.addAnchor(anchor)
        return anchor.id
    }

    func removeWorldAnchor(_ id: UUID) async {
        try? await worldTracking?.removeAnchor(forID: id)
    }

    /// World anchors the system has restored or tracked so far this session.
    func worldAnchors() async -> [WorldAnchor] {
        await worldTracking?.allAnchors ?? []
    }

    // MARK: Updates

    private func apply(_ update: AnchorUpdate<MeshAnchor>) {
        let anchor = update.anchor
        onMeshAnchor?(anchor, update.event)
        switch update.event {
        case .added, .updated:
            meshAnchors[anchor.id] = anchor
            updateEntity(for: anchor)
        case .removed:
            meshAnchors[anchor.id] = nil
            meshEntities.removeValue(forKey: anchor.id)?.removeFromParent()
        }
    }

    private func apply(_ update: AnchorUpdate<PlaneAnchor>) {
        onPlaneAnchor?(update.anchor, update.event)
        switch update.event {
        case .added, .updated: planeAnchors[update.anchor.id] = update.anchor
        case .removed: planeAnchors[update.anchor.id] = nil
        }
    }

    private func apply(_ update: AnchorUpdate<RoomAnchor>) {
        let anchor = update.anchor
        switch update.event {
        case .added, .updated:
            roomAnchors[anchor.id] = anchor
            if anchor.isCurrentRoom { currentRoomID = anchor.id }
            else if currentRoomID == anchor.id { currentRoomID = nil }
        case .removed:
            roomAnchors[anchor.id] = nil
            if currentRoomID == anchor.id { currentRoomID = nil }
        }
    }

    private static let wireframe: UnlitMaterial = {
        var material = UnlitMaterial(color: UIColor.cyan.withAlphaComponent(0.6))
        material.triangleFillMode = .lines
        material.blending = .transparent(opacity: 0.6)
        return material
    }()

    private func updateEntity(for anchor: MeshAnchor) {
        guard let mesh = try? anchor.geometry.localChunk().meshResource() else { return }
        let entity: ModelEntity
        if let existing = meshEntities[anchor.id] {
            entity = existing
            entity.model?.mesh = mesh
        } else {
            entity = ModelEntity(mesh: mesh, materials: [Self.wireframe])
            entity.components.set(LiveMeshComponent())
            entity.components.set(InputTargetComponent())
            meshEntities[anchor.id] = entity
            liveMeshRoot.addChild(entity)
        }
        entity.transform = Transform(matrix: anchor.originFromAnchorTransform)
        if wantsMeshCollision {
            // At most every two seconds per anchor: shape generation is slow.
            let now = CACurrentMediaTime()
            if now - (lastCollisionUpdate[anchor.id] ?? 0) > 2 {
                lastCollisionUpdate[anchor.id] = now
                Task { await Self.updateCollision(entity, mesh: mesh) }
            }
        }
    }

    private func refreshAllCollisions() async {
        for entity in meshEntities.values {
            guard let mesh = entity.model?.mesh else { continue }
            await Self.updateCollision(entity, mesh: mesh)
        }
    }

    private static func updateCollision(_ entity: ModelEntity, mesh: MeshResource) async {
        guard let shape = try? await ShapeResource.generateStaticMesh(from: mesh) else { return }
        entity.components.set(CollisionComponent(shapes: [shape], isStatic: true))
    }
}
