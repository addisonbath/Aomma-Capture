import CaptureKit
import RealityKit
import SwiftUI

/// The mixed immersive space: the live mesh, the scan and AommA's objects in the
/// room. Runs the spatial session while open, since ARKit only delivers data then.
///
/// Gestures: drag or turn the orange handle to place the scan; tap an object to
/// select it, drag it along the floor, or turn it; in measure mode, tap the live mesh twice.
struct ImmersiveView: View {
    @Environment(AppModel.self) private var model
    @State private var dragStart: DragStart?
    @State private var turnStart: TurnStart?

    private struct DragStart {
        var entityPosition: SIMD3<Float>
        var location: SIMD3<Float>
        var scan: YawTransform
    }

    private struct TurnStart {
        var orientation: simd_quatf
        var scan: YawTransform
        var pivot: SIMD3<Float>
    }

    var body: some View {
        RealityView { content in
            content.add(model.root)
        }
        .gesture(tap)
        .gesture(drag)
        .simultaneousGesture(turn)
        .task {
            model.session.showsLiveMesh = model.mode == .capture
            await model.session.start()
        }
        .onAppear { model.isImmersiveSpaceOpen = true }
        .onDisappear {
            model.isImmersiveSpaceOpen = false
            model.session.stop()
        }
    }

    private var review: ReviewModel { model.review }

    private var tap: some Gesture {
        SpatialTapGesture()
            .targetedToAnyEntity()
            .onEnded { value in
                if review.isMeasuring, value.entity.components.has(LiveMeshComponent.self) {
                    review.addMeasurePoint(value.convert(value.location3D, from: .local, to: .scene))
                } else if review.stage == .reviewing, let object = review.object(for: value.entity) {
                    review.selectedObjectID = object.id
                }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .targetedToAnyEntity()
            .onChanged { value in
                let location = value.convert(value.location3D, from: .local, to: .scene)
                let target = movableEntity(value.entity)
                guard let target else { return }
                if dragStart == nil {
                    dragStart = DragStart(entityPosition: target.position(relativeTo: nil), location: location, scan: review.headsetFromScan)
                }
                guard let start = dragStart else { return }
                // Along the floor only: height comes from the floor fit, not the hand.
                let delta = SIMD3(location.x - start.location.x, 0, location.z - start.location.z)
                target.setPosition(start.entityPosition + delta, relativeTo: nil)
                if target === review.handle {
                    review.moveScan(from: start.scan, by: delta)
                }
            }
            .onEnded { value in
                dragStart = nil
                if let object = review.object(for: value.entity), review.stage == .reviewing {
                    review.recordMove(object.id)
                }
            }
    }

    private var turn: some Gesture {
        RotateGesture3D(constrainedToAxis: .y)
            .targetedToAnyEntity()
            .onChanged { value in
                guard let target = movableEntity(value.entity) else { return }
                if turnStart == nil {
                    turnStart = TurnStart(orientation: target.orientation(relativeTo: nil), scan: review.headsetFromScan, pivot: target.position(relativeTo: nil))
                }
                guard let start = turnStart else { return }
                let q = value.rotation.quaternion
                // Signed angle about +Y from the gesture's rotation.
                let angle = Float(2 * atan2(q.imag.y, q.real))
                if target === review.handle {
                    review.turnScan(from: start.scan, by: angle, about: start.pivot)
                } else {
                    target.setOrientation(simd_quatf(angle: angle, axis: [0, 1, 0]) * start.orientation, relativeTo: nil)
                }
            }
            .onEnded { value in
                turnStart = nil
                if let object = review.object(for: value.entity), review.stage == .reviewing {
                    review.recordMove(object.id)
                }
            }
    }

    /// The entity a drag or turn moves: the placement handle while aligning, an
    /// AommA object (its marked ancestor) while reviewing, otherwise nothing.
    private func movableEntity(_ entity: Entity) -> Entity? {
        if review.stage == .aligning, entity.components.has(PlacementHandleComponent.self) {
            return entity
        }
        if review.stage == .reviewing, !review.isMeasuring, let object = review.object(for: entity) {
            review.selectedObjectID = object.id
            return object.entity
        }
        return nil
    }
}
