import CaptureKit
import Foundation
import simd
import Testing

struct PoseCorrectionTests {
    static func pose(yawDegrees: Float, at position: SIMD3<Float>) -> simd_float4x4 {
        var t = simd_float4x4(simd_quatf(angle: yawDegrees * .pi / 180, axis: [0, 1, 0]))
        t.columns.3 = SIMD4(position, 1)
        return t
    }

    @Test func identityWhenTheAnchorDidNotMove() {
        let placed = Self.pose(yawDegrees: 30, at: [1, 1.5, -2])
        let correction = AnchorCorrection(placed: placed, now: placed)
        let movement = correction.movement(of: Self.pose(yawDegrees: -70, at: [0.3, 1.2, 0.5]))
        #expect(movement.translationCm < 0.001)
        #expect(movement.rotationDegrees < 0.05)
    }

    @Test func shiftedAnchorShiftsTheShot() {
        // ARKit moved its map 5 cm along x after the shot, as in scan Living3.
        let placed = Self.pose(yawDegrees: 40, at: [1, 1.4, -2])
        let now = simd_float4x4(translation: [0.05, 0, 0]) * placed
        let correction = AnchorCorrection(placed: placed, now: now)
        let corrected = correction.apply(placed)
        #expect(simd_distance(corrected.position, now.position) < 1e-5)
        let movement = correction.movement(of: placed)
        #expect(abs(movement.translationCm - 5) < 0.01)
        #expect(movement.rotationDegrees < 0.05)
    }

    @Test func turnedMapMovesNearbyPoseAndTurnsIt() {
        // A 2-degree turn about the anchor: a pose 1 m away moves about 3.5 cm.
        let placed = Self.pose(yawDegrees: 0, at: [0, 1.5, 0])
        let turn = simd_float4x4(simd_quatf(angle: 2 * .pi / 180, axis: [0, 1, 0]))
        let now = simd_float4x4(translation: placed.position) * turn * simd_float4x4(translation: -placed.position) * placed
        let correction = AnchorCorrection(placed: placed, now: now)
        let nearby = Self.pose(yawDegrees: 90, at: [1, 1.5, 0])
        let movement = correction.movement(of: nearby)
        #expect(abs(movement.rotationDegrees - 2) < 0.01)
        #expect(abs(movement.translationCm - 3.49) < 0.02)
    }

    @Test func commutesWithImageRotation() {
        let placed = Self.pose(yawDegrees: 10, at: [0, 1, 0])
        let now = simd_float4x4(translation: [0, 0, 0.03]) * simd_float4x4(simd_quatf(angle: 0.01, axis: [0, 1, 0])) * placed
        let correction = AnchorCorrection(placed: placed, now: now)
        let shot = Self.pose(yawDegrees: 25, at: [0.2, 1.1, 0.1])
        for rotation in [ImageRotation.none, .clockwise, .half, .counterclockwise] {
            let a = rotation.transform(correction.apply(shot))
            let b = correction.apply(rotation.transform(shot))
            #expect(flatten(a).elementsEqual(flatten(b)) { abs($0 - $1) < 1e-5 })
        }
    }

    @Test func nearestIndex() {
        let times: [TimeInterval] = [1, 3, 7]
        #expect(AnchorCorrection.nearestIndex(to: 0, in: times) == 0)
        #expect(AnchorCorrection.nearestIndex(to: 1.9, in: times) == 0)
        #expect(AnchorCorrection.nearestIndex(to: 2.1, in: times) == 1)
        #expect(AnchorCorrection.nearestIndex(to: 5.5, in: times) == 2)
        #expect(AnchorCorrection.nearestIndex(to: 9, in: times) == 2)
        #expect(AnchorCorrection.nearestIndex(to: 3, in: []) == nil)
    }
}

private extension simd_float4x4 {
    init(translation: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4(translation, 1)
    }
}
