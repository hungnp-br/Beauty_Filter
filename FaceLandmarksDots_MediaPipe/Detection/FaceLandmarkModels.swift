import CoreGraphics

/// Same public face format as the old Vision demo.
/// - boundingBox: normalized image rect, origin at top-left of the already-oriented frame.
/// - feature.points: normalized points inside boundingBox, exactly like the old renderer expects.
/// - fullMeshPoints: optional full MediaPipe normalized points in image space, origin top-left.
struct FaceLandmarkResult {
    let boundingBox: CGRect
    let features: [LandmarkFeature]
    let fullMeshPoints: [CGPoint]
}

struct LandmarkFeature {
    let kind: LandmarkFeatureKind
    let points: [CGPoint]
}

enum LandmarkFeatureKind: CaseIterable {
    case faceContour
    case leftEye
    case rightEye
    case leftEyebrow
    case rightEyebrow
    case nose
    case noseCrest
    case medianLine
    case outerLips
    case innerLips
    case leftPupil
    case rightPupil
}
