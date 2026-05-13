import Foundation

/// MediaPipe Face Landmarker returns a 478-point mesh.
/// These groups adapt the dense mesh into the same semantic regions used by the old VNFaceLandmarks2D project.
/// The lip indices are the important part for this rewrite: no rectangle, no fake mouth aperture.
enum MediaPipeFaceMeshGroups {
    static let faceContour = [
        10, 338, 297, 332, 284, 251, 389, 356, 454, 323,
        361, 288, 397, 365, 379, 378, 400, 377, 152, 148,
        176, 149, 150, 136, 172, 58, 132, 93, 234, 127,
        162, 21, 54, 103, 67, 109
    ]

    static let leftEye = [
        33, 246, 161, 160, 159, 158, 157, 173,
        133, 155, 154, 153, 145, 144, 163, 7
    ]

    static let rightEye = [
        362, 398, 384, 385, 386, 387, 388, 466,
        263, 249, 390, 373, 374, 380, 381, 382
    ]

    static let leftEyebrow = [70, 63, 105, 66, 107, 55, 65, 52, 53, 46]
    static let rightEyebrow = [336, 296, 334, 293, 300, 276, 283, 282, 295, 285]

    static let nose = [
        1, 2, 98, 97, 64, 48, 115, 220, 45,
        4, 275, 440, 344, 278, 294, 326, 327
    ]

    static let noseCrest = [6, 197, 195, 5, 4, 1, 19, 94, 2]
    static let medianLine = [10, 151, 9, 8, 168, 6, 197, 195, 5, 4, 1, 19, 94, 2, 164, 0, 17, 18, 200, 199, 175, 152]

    /// Outer border of the visible lip tissue.
    /// Loop starts near subject's left mouth corner, follows upper outer lip to right corner,
    /// then lower outer lip back to the start.
    static let outerLips = [
        61, 185, 40, 39, 37, 0, 267, 269, 270, 409,
        291, 375, 321, 405, 314, 17, 84, 181, 91, 146
    ]

    /// True mouth opening contour from the dense mesh.
    /// This replaces the old fake rectangle/oval inner mouth logic. Finally, civilization.
    static let innerLips = [
        78, 191, 80, 81, 82, 13, 312, 311, 310, 415,
        308, 324, 318, 402, 317, 14, 87, 178, 88, 95
    ]

    /// Iris points exist when the model outputs 478 landmarks.
    static let leftPupil = [468, 469, 470, 471, 472]
    static let rightPupil = [473, 474, 475, 476, 477]

    static let regionMap: [(LandmarkFeatureKind, [Int])] = [
        (.faceContour, faceContour),
        (.leftEye, leftEye),
        (.rightEye, rightEye),
        (.leftEyebrow, leftEyebrow),
        (.rightEyebrow, rightEyebrow),
        (.nose, nose),
        (.noseCrest, noseCrest),
        (.medianLine, medianLine),
        (.outerLips, outerLips),
        (.innerLips, innerLips),
        (.leftPupil, leftPupil),
        (.rightPupil, rightPupil)
    ]
}
