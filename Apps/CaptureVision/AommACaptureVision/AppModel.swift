import CaptureKit
import Observation
import RealityKit

/// The app's state: which mode the window is in, the shared spatial session,
/// the capture and the review.
@MainActor
@Observable
final class AppModel {
    enum Mode { case home, capture, review }

    static let immersiveSpaceID = "Room"

    var mode = Mode.home
    /// Whether the immersive space is open, as the space itself reports.
    var isImmersiveSpaceOpen = false

    let session = SpatialSession()
    let capture = VisionCapture()
    let review: ReviewModel
    /// Everything the immersive space shows.
    let root = Entity()

    init() {
        review = ReviewModel(session: session)
        root.addChild(session.liveMeshRoot)
        root.addChild(review.root)
    }
}
