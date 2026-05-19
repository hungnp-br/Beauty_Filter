import CoreGraphics
import CoreImage
import Foundation
import UIKit

/// Separate experimental renderer that uses a CI compositing pipeline.
/// Kept isolated from `LandmarkRenderer` so CPU path stays unchanged.
final class LandmarkRendererGPUExperiment {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var smoothedSkinColor = UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
    private var renderFrameCounter: Int = 0
    private var cachedSampledSkinColor = UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
    private let skinSampleIntervalFrames: Int = 8
    private var foreheadMouthStartTime: CFTimeInterval?
    private var foreheadLeftEyeStartTime: CFTimeInterval?
    private var foreheadRightEyeStartTime: CFTimeInterval?
    private var foreheadLeftBrowStartTime: CFTimeInterval?
    private var foreheadRightBrowStartTime: CFTimeInterval?
    private var foreheadNoseStartTime: CFTimeInterval?

    private var latestAdvanceToken: Int = 0
    private var handledAdvanceToken: Int = 0
    private var latestGameStartToken: Int = 0
    private var handledGameStartToken: Int = 0
    private var isGameStarted: Bool = false
    private var showStaticFacePartsMode: Bool = false
    private var activeStaticZoomGroup: Int = 0
    private var staticZoomGroupStartTime: CFTimeInterval?
    private var frozenStaticZoomScales: [CGFloat] = Array(repeating: 0.35, count: 4)

    private var activeFallingPart: Int = 0

    private var frozenMouthY: CGFloat?
    private var frozenLeftEyeY: CGFloat?
    private var frozenRightEyeY: CGFloat?
    private var frozenLeftBrowY: CGFloat?
    private var frozenRightBrowY: CGFloat?
    private var frozenNoseY: CGFloat?

    func render(pixelBuffer: CVPixelBuffer,
                orientation: CGImagePropertyOrientation,
                faces: [FaceLandmarkResult],
                dotSize: CGFloat,
                showBoundingBox: Bool,
                showFeatureLines: Bool,
                showFullMesh: Bool,
                gameStarted: Bool,
                gameStartToken: Int,
                showStaticFaceParts: Bool = false,
                advanceToken: Int = 0) -> CGImage? {
        _ = dotSize
        _ = showBoundingBox
        _ = showFeatureLines
        _ = showFullMesh

        latestAdvanceToken = advanceToken
        latestGameStartToken = gameStartToken
        isGameStarted = gameStarted
        showStaticFacePartsMode = showStaticFaceParts

        if latestGameStartToken != handledGameStartToken {
            handledGameStartToken = latestGameStartToken
            handledAdvanceToken = latestAdvanceToken
            activeFallingPart = 0
            foreheadMouthStartTime = nil
            foreheadLeftEyeStartTime = nil
            foreheadRightEyeStartTime = nil
            foreheadLeftBrowStartTime = nil
            foreheadRightBrowStartTime = nil
            foreheadNoseStartTime = nil
            frozenMouthY = nil
            frozenLeftEyeY = nil
            frozenRightEyeY = nil
            frozenLeftBrowY = nil
            frozenRightBrowY = nil
            frozenNoseY = nil

            activeStaticZoomGroup = 0
            staticZoomGroupStartTime = nil
            frozenStaticZoomScales = Array(repeating: 0.42, count: 4)
        }


        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let normalizedBase = oriented.transformed(by: CGAffineTransform(translationX: -oriented.extent.origin.x,
                                                                         y: -oriented.extent.origin.y))
        let extent = CGRect(origin: .zero, size: oriented.extent.integral.size)


        var output = normalizedBase
        for face in faces {
            output = applyFaceEffects(to: output, face: face, extent: extent)
        }

        return ciContext.createCGImage(output, from: extent)
    }

    private func applyFaceEffects(to image: CIImage,
                                  face: FaceLandmarkResult,
                                  extent: CGRect) -> CIImage {
        renderFrameCounter &+= 1
        let faceBox = convertBoundingBox(face.boundingBox, imageSize: extent.size)
        let cached = makeFeatureMap(face: face, imageSize: extent.size)
        let faceAxisAngle = axisAngleFromMedianLine(cachedPoints: cached)
        let horizontalToFaceAxis = faceAxisAngle - (.pi * 0.5)
        let skin = stableSkinColor(around: faceBox, in: image)

        var out = image

        // Same conceal logic family as CPU path.
        let lips = (cached[.outerLips] ?? []) + (cached[.innerLips] ?? [])
        out = applyConceal(on: out,
                           points: lips,
                           skinColor: skin,
                           expandX: 1.3,
                           expandY: 1.3,
                           centerYOffsetRatio: 0,
                           centerSolidRadius: 0.72,
                           forcedAngle: horizontalToFaceAxis,
                           fadeEndRadius: 1.12,
                           extent: extent)

        let leftEyeBrow = (cached[.leftEye] ?? []) + (cached[.leftEyebrow] ?? [])
        out = applyConceal(on: out,
                           points: leftEyeBrow,
                           skinColor: skin,
                           expandX: 1.64,
                           expandY: 1.92,
                           centerYOffsetRatio: -0.12,
                           centerSolidRadius: 0.40,
                           forcedAngle: horizontalToFaceAxis,
                           fadeEndRadius: 1.12,
                           extent: extent)

        let rightEyeBrow = (cached[.rightEye] ?? []) + (cached[.rightEyebrow] ?? [])
        out = applyConceal(on: out,
                           points: rightEyeBrow,
                           skinColor: skin,
                           expandX: 1.64,
                           expandY: 1.92,
                           centerYOffsetRatio: -0.12,
                           centerSolidRadius: 0.40,
                           forcedAngle: horizontalToFaceAxis,
                           fadeEndRadius: 1.12,
                           extent: extent)

        let nose = (cached[.nose] ?? []) + (cached[.noseCrest] ?? [])
        out = applyConceal(on: out,
                           points: nose,
                           skinColor: skin,
                           expandX: 1.5,
                           expandY: 2.2,
                           centerYOffsetRatio: -0.24,
                           centerSolidRadius: 0.40,
                           forcedAngle: faceAxisAngle + (.pi * 0.5),
                           fadeEndRadius: 0.78,
                           extent: extent)

        if showStaticFacePartsMode {
            return applyStaticDropPartsOnFace(on: out,
                                              sourceBase: image,
                                              cached: cached,
                                              faceBox: faceBox)
        }

        guard isGameStarted else {
            return out
        }

        // Forehead pieces fall in sequence:
        // mouth -> left eye -> right eye -> left eyebrow -> right eyebrow -> nose.
        let now = CFAbsoluteTimeGetCurrent()
        if foreheadMouthStartTime == nil { foreheadMouthStartTime = now }

        let manualAdvanceRequested = latestAdvanceToken != handledAdvanceToken
        var advanceConsumed = false
        if manualAdvanceRequested {
            print("[DROP][GPU] pending token=\(latestAdvanceToken) handled=\(handledAdvanceToken) stage=\(activeFallingPart)")
        }

        // Ensure next part always starts once previous part is frozen.
        if frozenMouthY != nil, foreheadLeftEyeStartTime == nil { foreheadLeftEyeStartTime = now - 0.8 }
        if frozenLeftEyeY != nil, foreheadRightEyeStartTime == nil { foreheadRightEyeStartTime = now - 0.8 }
        if frozenRightEyeY != nil, foreheadLeftBrowStartTime == nil { foreheadLeftBrowStartTime = now - 0.8 }
        if frozenLeftBrowY != nil, foreheadRightBrowStartTime == nil { foreheadRightBrowStartTime = now - 0.8 }
        if frozenRightBrowY != nil, foreheadNoseStartTime == nil { foreheadNoseStartTime = now - 0.8 }

        let offscreenY = extent.maxY + faceBox.height * 0.20
        let mouthSpeed = faceBox.height * 0.55
        let eyeSpeed = faceBox.height * 0.50
        let browSpeed = faceBox.height * 0.48
        let noseSpeed = faceBox.height * 0.46

        var currentMouthY: CGFloat?
        var currentLeftEyeY: CGFloat?
        var currentRightEyeY: CGFloat?
        var currentLeftBrowY: CGFloat?
        var currentRightBrowY: CGFloat?
        var currentNoseY: CGFloat?

        var mouthOffscreen = false
        if let outer = cached[.outerLips],
           let inner = cached[.innerLips],
           let mouthCenter = center(of: outer) {
            let scaledOuter = outer.map { p in
                CGPoint(x: mouthCenter.x + (p.x - mouthCenter.x) * 1.10,
                        y: mouthCenter.y + (p.y - mouthCenter.y) * 1.12)
            }
            let mouthStartY = extent.minY - faceBox.height * 0.45
            let mouthY = mouthStartY + CGFloat(now - (foreheadMouthStartTime ?? now)) * mouthSpeed
            currentMouthY = mouthY
            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 0 && frozenMouthY == nil {
                frozenMouthY = (mouthY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 1
                if foreheadLeftEyeStartTime == nil { foreheadLeftEyeStartTime = now - 0.8 }
                advanceConsumed = true
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                print("[DROP][GPU] consume token=\(latestAdvanceToken) stage=\(activeFallingPart)")
                handledAdvanceToken = latestAdvanceToken
            }
            let drawMouthY = (frozenMouthY != nil) ? (faceBox.midY + (frozenMouthY ?? 0) * faceBox.height) : mouthY
            mouthOffscreen = (frozenMouthY == nil) ? (mouthY > offscreenY) : true
            if drawMouthY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: scaledOuter,
                                          targetCenter: CGPoint(x: faceBox.midX, y: drawMouthY),
                                          scaleX: 1.0,
                                          scaleY: 1.0,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.012,
                                          radialMask: false,
                                          useSmoothPath: true)
            }
            _ = inner
        }

        var leftEyeOffscreen = false
        var rightEyeOffscreen = false
        if let leftEye = cached[.leftEye], let rightEye = cached[.rightEye],
           let leftEyeCenter = center(of: leftEye),
           let rightEyeCenter = center(of: rightEye) {
            let eyeStartY = extent.minY - faceBox.height * 0.42

            if activeFallingPart >= 1, foreheadLeftEyeStartTime == nil {
                foreheadLeftEyeStartTime = now - 0.8
            }

            let leftY: CGFloat
            if let leftStart = foreheadLeftEyeStartTime {
                leftY = eyeStartY + CGFloat(now - leftStart) * eyeSpeed
                currentLeftEyeY = leftY
                leftEyeOffscreen = leftY > offscreenY
            } else {
                leftY = eyeStartY
                currentLeftEyeY = leftY
            }

            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 1 && frozenLeftEyeY == nil && foreheadLeftEyeStartTime != nil {
                frozenLeftEyeY = (leftY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 2
                if foreheadRightEyeStartTime == nil { foreheadRightEyeStartTime = now - 0.8 }
                advanceConsumed = true
                handledAdvanceToken = latestAdvanceToken
            }
            let drawLeftEyeY = (frozenLeftEyeY != nil) ? (faceBox.midY + (frozenLeftEyeY ?? 0) * faceBox.height) : leftY
            leftEyeOffscreen = (frozenLeftEyeY == nil) ? leftEyeOffscreen : true

            if drawLeftEyeY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: leftEye,
                                          targetCenter: CGPoint(x: leftEyeCenter.x, y: drawLeftEyeY),
                                          scaleX: 1.45,
                                          scaleY: 1.45,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.012)
            }

            if activeFallingPart >= 2, foreheadRightEyeStartTime == nil {
                foreheadRightEyeStartTime = now - 0.8
            }

            let rightY: CGFloat
            if let rightStart = foreheadRightEyeStartTime {
                rightY = eyeStartY + CGFloat(now - rightStart) * eyeSpeed
                currentRightEyeY = rightY
                rightEyeOffscreen = rightY > offscreenY
            } else {
                rightY = eyeStartY
                currentRightEyeY = rightY
            }

            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 2 && frozenRightEyeY == nil && foreheadRightEyeStartTime != nil {
                frozenRightEyeY = (rightY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 3
                if foreheadLeftBrowStartTime == nil { foreheadLeftBrowStartTime = now - 0.8 }
                advanceConsumed = true
                handledAdvanceToken = latestAdvanceToken
            }
            let drawRightEyeY = (frozenRightEyeY != nil) ? (faceBox.midY + (frozenRightEyeY ?? 0) * faceBox.height) : rightY
            rightEyeOffscreen = (frozenRightEyeY == nil) ? rightEyeOffscreen : true

            if drawRightEyeY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: rightEye,
                                          targetCenter: CGPoint(x: rightEyeCenter.x, y: drawRightEyeY),
                                          scaleX: 1.45,
                                          scaleY: 1.45,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.012)
            }
        }

        var leftBrowOffscreen = false
        var rightBrowOffscreen = false
        if let leftBrow = cached[.leftEyebrow], let rightBrow = cached[.rightEyebrow],
           let leftBrowCenter = center(of: leftBrow),
           let rightBrowCenter = center(of: rightBrow) {
            let browStartY = extent.minY - faceBox.height * 0.40

            if activeFallingPart >= 3, foreheadLeftBrowStartTime == nil {
                foreheadLeftBrowStartTime = now - 0.8
            }

            let leftBrowY: CGFloat
            if let leftBrowStart = foreheadLeftBrowStartTime {
                leftBrowY = browStartY + CGFloat(now - leftBrowStart) * browSpeed
                currentLeftBrowY = leftBrowY
                leftBrowOffscreen = leftBrowY > offscreenY
            } else {
                leftBrowY = browStartY
                currentLeftBrowY = leftBrowY
            }

            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 3 && frozenLeftBrowY == nil && foreheadLeftBrowStartTime != nil {
                frozenLeftBrowY = (leftBrowY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 4
                if foreheadRightBrowStartTime == nil { foreheadRightBrowStartTime = now - 0.8 }
                advanceConsumed = true
                handledAdvanceToken = latestAdvanceToken
            }
            let drawLeftBrowY = (frozenLeftBrowY != nil) ? (faceBox.midY + (frozenLeftBrowY ?? 0) * faceBox.height) : leftBrowY
            leftBrowOffscreen = (frozenLeftBrowY == nil) ? leftBrowOffscreen : true

            if drawLeftBrowY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: leftBrow,
                                          targetCenter: CGPoint(x: leftBrowCenter.x, y: drawLeftBrowY),
                                          scaleX: 1.0,
                                          scaleY: 1.0,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.012)
            }

            if activeFallingPart >= 4, foreheadRightBrowStartTime == nil {
                foreheadRightBrowStartTime = now - 0.8
            }

            let rightBrowY: CGFloat
            if let rightBrowStart = foreheadRightBrowStartTime {
                rightBrowY = browStartY + CGFloat(now - rightBrowStart) * browSpeed
                currentRightBrowY = rightBrowY
                rightBrowOffscreen = rightBrowY > offscreenY
            } else {
                rightBrowY = browStartY
                currentRightBrowY = rightBrowY
            }

            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 4 && frozenRightBrowY == nil && foreheadRightBrowStartTime != nil {
                frozenRightBrowY = (rightBrowY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 5
                if foreheadNoseStartTime == nil { foreheadNoseStartTime = now - 0.8 }
                advanceConsumed = true
                handledAdvanceToken = latestAdvanceToken
            }
            let drawRightBrowY = (frozenRightBrowY != nil) ? (faceBox.midY + (frozenRightBrowY ?? 0) * faceBox.height) : rightBrowY
            rightBrowOffscreen = (frozenRightBrowY == nil) ? rightBrowOffscreen : true

            if drawRightBrowY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: rightBrow,
                                          targetCenter: CGPoint(x: rightBrowCenter.x, y: drawRightBrowY),
                                          scaleX: 1.0,
                                          scaleY: 1.0,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.012)
            }
        }

        let noseCrestPoints = cached[.noseCrest] ?? []
        let noseRegionPoints = cached[.nose] ?? []
        let noseShapePoints = convexHull(of: noseCrestPoints + noseRegionPoints)
        if let noseCenter = center(of: noseShapePoints), !noseShapePoints.isEmpty {
            let noseStartY = extent.minY - faceBox.height * 0.44

            if activeFallingPart >= 5, foreheadNoseStartTime == nil {
                foreheadNoseStartTime = now - 0.8
            }

            let noseY: CGFloat
            if let noseStart = foreheadNoseStartTime {
                noseY = noseStartY + CGFloat(now - noseStart) * noseSpeed
                currentNoseY = noseY
            } else {
                noseY = noseStartY
                currentNoseY = noseY
            }

            if manualAdvanceRequested && !advanceConsumed && activeFallingPart == 5 && frozenNoseY == nil && foreheadNoseStartTime != nil {
                frozenNoseY = (noseY - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 6
                advanceConsumed = true
                handledAdvanceToken = latestAdvanceToken
            }
            let drawNoseY = (frozenNoseY != nil) ? (faceBox.midY + (frozenNoseY ?? 0) * faceBox.height) : noseY

            if drawNoseY <= offscreenY {
                out = applyForeheadCutout(on: out,
                                          sourceBase: image,
                                          sourcePoints: noseShapePoints,
                                          targetCenter: CGPoint(x: noseCenter.x, y: drawNoseY),
                                          scaleX: 1.15,
                                          scaleY: 1.15,
                                          softenRadius: 0,
                                          edgeFeather: faceBox.width * 0.014,
                                          radialMask: true,
                                          useSmoothPath: true)
            }
        }

        if manualAdvanceRequested && !advanceConsumed {
            switch activeFallingPart {
            case 0 where frozenMouthY == nil:
                let y = currentMouthY ?? (extent.minY - faceBox.height * 0.45)
                frozenMouthY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 1
                if foreheadLeftEyeStartTime == nil { foreheadLeftEyeStartTime = now - 0.8 }
            case 1 where frozenLeftEyeY == nil:
                let y = currentLeftEyeY ?? (extent.minY - faceBox.height * 0.42)
                frozenLeftEyeY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 2
                if foreheadRightEyeStartTime == nil { foreheadRightEyeStartTime = now - 0.8 }
            case 2 where frozenRightEyeY == nil:
                let y = currentRightEyeY ?? (extent.minY - faceBox.height * 0.42)
                frozenRightEyeY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 3
                if foreheadLeftBrowStartTime == nil { foreheadLeftBrowStartTime = now - 0.8 }
            case 3 where frozenLeftBrowY == nil:
                let y = currentLeftBrowY ?? (extent.minY - faceBox.height * 0.40)
                frozenLeftBrowY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 4
                if foreheadRightBrowStartTime == nil { foreheadRightBrowStartTime = now - 0.8 }
            case 4 where frozenRightBrowY == nil:
                let y = currentRightBrowY ?? (extent.minY - faceBox.height * 0.40)
                frozenRightBrowY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 5
                if foreheadNoseStartTime == nil { foreheadNoseStartTime = now - 0.8 }
            case 5 where frozenNoseY == nil:
                let y = currentNoseY ?? (extent.minY - faceBox.height * 0.44)
                frozenNoseY = (y - faceBox.midY) / max(faceBox.height, 1)
                activeFallingPart = 6
            default:
                break
            }
            handledAdvanceToken = latestAdvanceToken
        }

        return out
    }

    private func applyStaticDropPartsOnFace(on image: CIImage,
                                            sourceBase: CIImage,
                                            cached: [LandmarkFeatureKind: [CGPoint]],
                                            faceBox: CGRect) -> CIImage {
        var out = image

        let now = CFAbsoluteTimeGetCurrent()
        if staticZoomGroupStartTime == nil {
            staticZoomGroupStartTime = now
        }

        let minScale: CGFloat = 0.42
        let maxScale: CGFloat = 1.55
        let period: CFTimeInterval = 1.1
        let elapsed = now - (staticZoomGroupStartTime ?? now)
        let phase = CGFloat((elapsed.truncatingRemainder(dividingBy: period)) / period)
        let wave = 0.5 - 0.5 * cos(phase * 2 * .pi)
        let activeScale = minScale + wave * (maxScale - minScale)

        if latestAdvanceToken != handledAdvanceToken {
            if activeStaticZoomGroup < frozenStaticZoomScales.count {
                frozenStaticZoomScales[activeStaticZoomGroup] = activeScale
                activeStaticZoomGroup = min(activeStaticZoomGroup + 1, frozenStaticZoomScales.count)
                staticZoomGroupStartTime = now
            }
            handledAdvanceToken = latestAdvanceToken
        }

        func scaleForGroup(_ groupIndex: Int) -> CGFloat {
            if groupIndex < activeStaticZoomGroup {
                return frozenStaticZoomScales[groupIndex]
            }
            if groupIndex == activeStaticZoomGroup {
                return activeScale
            }
            return minScale
        }

        let browScale = scaleForGroup(0)
        let eyeScale = scaleForGroup(1)
        let noseScale = scaleForGroup(2)
        let mouthScale = scaleForGroup(3)

        let leftBrow = cached[.leftEyebrow] ?? []
        let rightBrow = cached[.rightEyebrow] ?? []
        if let leftBrowCenter = center(of: leftBrow),
           let rightBrowCenter = center(of: rightBrow),
           !leftBrow.isEmpty, !rightBrow.isEmpty {
            let browPairCenter = CGPoint(x: (leftBrowCenter.x + rightBrowCenter.x) * 0.5,
                                         y: (leftBrowCenter.y + rightBrowCenter.y) * 0.5)
            let browSpreadBoost: CGFloat = 1.35
            let browPairScale = browScale * browSpreadBoost
            let shiftedLeftBrowCenter = CGPoint(x: browPairCenter.x + (leftBrowCenter.x - browPairCenter.x) * browPairScale,
                                                y: browPairCenter.y + (leftBrowCenter.y - browPairCenter.y) * browPairScale)
            let shiftedRightBrowCenter = CGPoint(x: browPairCenter.x + (rightBrowCenter.x - browPairCenter.x) * browPairScale,
                                                 y: browPairCenter.y + (rightBrowCenter.y - browPairCenter.y) * browPairScale)

            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: leftBrow,
                                      targetCenter: shiftedLeftBrowCenter,
                                      scaleX: 1.5 * browScale,
                                      scaleY: 1.5 * browScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.012,
                                      radialMask: false,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: rightBrow,
                                      targetCenter: shiftedRightBrowCenter,
                                      scaleX: 1.5 * browScale,
                                      scaleY: 1.5 * browScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.012,
                                      radialMask: false,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
        }

        let leftEye = cached[.leftEye] ?? []
        let rightEye = cached[.rightEye] ?? []
        if let leftEyeCenter = center(of: leftEye),
           let rightEyeCenter = center(of: rightEye),
           !leftEye.isEmpty, !rightEye.isEmpty {
            let eyePairCenter = CGPoint(x: (leftEyeCenter.x + rightEyeCenter.x) * 0.5,
                                        y: (leftEyeCenter.y + rightEyeCenter.y) * 0.5)
            let eyeSpreadBoost: CGFloat = 1.28
            let eyePairScale = eyeScale * eyeSpreadBoost
            let shiftedLeftEyeCenter = CGPoint(x: eyePairCenter.x + (leftEyeCenter.x - eyePairCenter.x) * eyePairScale,
                                               y: eyePairCenter.y + (leftEyeCenter.y - eyePairCenter.y) * eyePairScale)
            let shiftedRightEyeCenter = CGPoint(x: eyePairCenter.x + (rightEyeCenter.x - eyePairCenter.x) * eyePairScale,
                                                y: eyePairCenter.y + (rightEyeCenter.y - eyePairCenter.y) * eyePairScale)

            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: leftEye,
                                      targetCenter: shiftedLeftEyeCenter,
                                      scaleX: 2.175 * eyeScale,
                                      scaleY: 2.175 * eyeScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.012,
                                      radialMask: false,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: rightEye,
                                      targetCenter: shiftedRightEyeCenter,
                                      scaleX: 2.175 * eyeScale,
                                      scaleY: 2.175 * eyeScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.012,
                                      radialMask: false,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
        }

        let noseShapePoints = convexHull(of: (cached[.noseCrest] ?? []) + (cached[.nose] ?? []))
        if let noseCenter = center(of: noseShapePoints), !noseShapePoints.isEmpty {
            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: noseShapePoints,
                                      targetCenter: noseCenter,
                                      scaleX: 1.725 * noseScale,
                                      scaleY: 1.725 * noseScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.014,
                                      radialMask: true,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
        }

        let lipsOuter = cached[.outerLips] ?? []
        if let mouthCenter = center(of: lipsOuter), !lipsOuter.isEmpty {
            let scaledOuter = lipsOuter.map { p in
                CGPoint(x: mouthCenter.x + (p.x - mouthCenter.x) * 1.10,
                        y: mouthCenter.y + (p.y - mouthCenter.y) * 1.12)
            }
            out = applyForeheadCutout(on: out,
                                      sourceBase: sourceBase,
                                      sourcePoints: scaledOuter,
                                      targetCenter: mouthCenter,
                                      scaleX: 1.5 * mouthScale,
                                      scaleY: 1.5 * mouthScale,
                                      softenRadius: 0,
                                      edgeFeather: faceBox.width * 0.012,
                                      radialMask: false,
                                      useSmoothPath: true,
                                      scaleSourceContent: true)
        }

        return out
    }

    private func applyConceal(on image: CIImage,
                              points: [CGPoint],
                              skinColor: UIColor,
                              expandX: CGFloat,
                              expandY: CGFloat,
                              centerYOffsetRatio: CGFloat,
                              centerSolidRadius: CGFloat,
                              forcedAngle: CGFloat?,
                              fadeEndRadius: CGFloat,
                              extent: CGRect) -> CIImage {
        guard points.count > 2 else { return image }
        guard let c = center(of: points) else { return image }
        let b = bounds(of: points)
        guard b.width > 2, b.height > 2 else { return image }

        let centerY = c.y + b.height * centerYOffsetRatio
        let drawCenter = CGPoint(x: c.x, y: centerY)
        let rect = CGRect(x: c.x - (b.width * expandX * 0.5),
                          y: centerY - (b.height * expandY * 0.5),
                          width: b.width * expandX,
                          height: b.height * expandY)

        let path = UIBezierPath(ovalIn: rect)
        let angle = forcedAngle ?? dominantAxisAngle(for: points)
        if abs(angle) > 0.0001 {
            let transform = CGAffineTransform(translationX: drawCenter.x, y: drawCenter.y)
                .rotated(by: angle)
                .translatedBy(x: -drawCenter.x, y: -drawCenter.y)
            path.apply(transform)
        }

        // Keep no-clip for outer fade, but keep a shaped solid core.
        let coreTransform = CGAffineTransform(translationX: drawCenter.x, y: drawCenter.y)
            .scaledBy(x: centerSolidRadius, y: centerSolidRadius)
            .translatedBy(x: -drawCenter.x, y: -drawCenter.y)
        let corePath = UIBezierPath(cgPath: path.cgPath)
        corePath.apply(coreTransform)
        let coreMask = maskImage(from: corePath, extent: extent)

        let radius = max(rect.width, rect.height) * 0.5 * fadeEndRadius
        let solidRadius = max(radius * centerSolidRadius, 1)
        let core = ciColor(from: skinColor, alpha: 1.0)
        let transparent = ciColor(from: skinColor, alpha: 0.0)

        guard let radial = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(cgPoint: drawCenter),
            "inputRadius0": solidRadius,
            "inputRadius1": radius,
            "inputColor0": core,
            "inputColor1": transparent
        ])?.outputImage else {
            return image
        }

        var base = image
        if let coreMask {
            let coreLayer = CIImage(color: core).cropped(to: extent)
            if let coreBlended = CIFilter(name: "CIBlendWithMask", parameters: [
                kCIInputImageKey: coreLayer,
                kCIInputBackgroundImageKey: base,
                kCIInputMaskImageKey: coreMask
            ])?.outputImage {
                base = coreBlended
            }
        }

        let concealLayer = radial.cropped(to: extent)
        return concealLayer.composited(over: base)
    }

    private func applyForeheadCutout(on image: CIImage,
                                     sourceBase: CIImage,
                                     sourcePoints: [CGPoint],
                                     targetCenter: CGPoint,
                                     scaleX: CGFloat,
                                     scaleY: CGFloat,
                                     softenRadius: CGFloat,
                                     edgeFeather: CGFloat = 0,
                                     radialMask: Bool = false,
                                     useSmoothPath: Bool = true,
                                     scaleSourceContent: Bool = false) -> CIImage {
        guard sourcePoints.count > 3 else { return image }
        guard let sourceCenter = center(of: sourcePoints) else { return image }

        let transformed = sourcePoints.map { p in
            CGPoint(x: targetCenter.x + (p.x - sourceCenter.x) * scaleX,
                    y: targetCenter.y + (p.y - sourceCenter.y) * scaleY)
        }
        let path = useSmoothPath ? closedSmoothPath(from: transformed) : closedPolygonPath(from: transformed)
        guard let rawMask = maskImage(from: path, extent: image.extent) else { return image }
        var mask: CIImage
        if edgeFeather > 0,
           let feathered = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: rawMask,
            kCIInputRadiusKey: edgeFeather
           ])?.outputImage?.cropped(to: image.extent) {
            mask = feathered
        } else {
            mask = rawMask
        }

        if radialMask {
            let maxRadius = transformed.reduce(CGFloat.zero) { acc, p in
                let dx = p.x - targetCenter.x
                let dy = p.y - targetCenter.y
                return max(acc, sqrt(dx * dx + dy * dy))
            }
            if maxRadius > 1,
               let radial = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(cgPoint: targetCenter),
                "inputRadius0": maxRadius * 0.35,
                "inputRadius1": maxRadius,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0)
               ])?.outputImage?.cropped(to: image.extent),
               let combined = CIFilter(name: "CIMultiplyCompositing", parameters: [
                kCIInputImageKey: mask,
                kCIInputBackgroundImageKey: radial
               ])?.outputImage?.cropped(to: image.extent) {
                mask = combined
            }
        }

        let dx = targetCenter.x - sourceCenter.x
        let dy = targetCenter.y - sourceCenter.y

        let sourceForCutout: CIImage
        if scaleSourceContent {
            let scaleTransform = CGAffineTransform(translationX: sourceCenter.x, y: sourceCenter.y)
                .scaledBy(x: scaleX, y: scaleY)
                .translatedBy(x: -sourceCenter.x, y: -sourceCenter.y)
            sourceForCutout = sourceBase.transformed(by: scaleTransform)
        } else {
            sourceForCutout = sourceBase
        }

        let translatedSource = sourceForCutout.transformed(by: .init(translationX: dx, y: dy))

        guard var out = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: translatedSource,
            kCIInputBackgroundImageKey: image,
            kCIInputMaskImageKey: mask
        ])?.outputImage else {
            return image
        }

        if softenRadius > 1,
           let soft = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(cgPoint: targetCenter),
            "inputRadius0": 0,
            "inputRadius1": softenRadius,
            "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 0.20),
            "inputColor1": CIColor(red: 1, green: 1, blue: 1, alpha: 0.0)
           ])?.outputImage?.cropped(to: image.extent) {
            out = soft.composited(over: out)
        }

        return out
    }

    private func stableSkinColor(around faceBounds: CGRect, in image: CIImage) -> UIColor {
        let extent = image.extent
        let sampleRect = CGRect(x: faceBounds.midX - faceBounds.width * 0.07,
                                y: faceBounds.minY + faceBounds.height * 0.12,
                                width: faceBounds.width * 0.14,
                                height: faceBounds.height * 0.09)
            .intersection(extent)
            .integral

        guard sampleRect.width > 1, sampleRect.height > 1 else { return smoothedSkinColor }

        let shouldResample = (renderFrameCounter % max(skinSampleIntervalFrames, 1)) == 0
        if shouldResample, let sampled = averageColor(in: sampleRect, image: image) {
            cachedSampledSkinColor = sampled
        }

        var sr: CGFloat = 0
        var sg: CGFloat = 0
        var sb: CGFloat = 0
        var sa: CGFloat = 0
        cachedSampledSkinColor.getRed(&sr, green: &sg, blue: &sb, alpha: &sa)

        var pr: CGFloat = 0
        var pg: CGFloat = 0
        var pb: CGFloat = 0
        var pa: CGFloat = 0
        smoothedSkinColor.getRed(&pr, green: &pg, blue: &pb, alpha: &pa)

        let maxStep: CGFloat = 0.03
        sr = clamp(sr, pr - maxStep, pr + maxStep)
        sg = clamp(sg, pg - maxStep, pg + maxStep)
        sb = clamp(sb, pb - maxStep, pb + maxStep)

        let alpha: CGFloat = 0.14
        var nr = pr + (sr - pr) * alpha
        var ng = pg + (sg - pg) * alpha
        var nb = pb + (sb - pb) * alpha

        let luminance = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
        let minL: CGFloat = 0.44
        let maxL: CGFloat = 0.78
        if luminance < minL {
            let gain = minL / max(luminance, 0.001)
            nr = min(nr * gain, 1.0)
            ng = min(ng * gain, 1.0)
            nb = min(nb * gain, 1.0)
        } else if luminance > maxL {
            let gain = maxL / luminance
            nr *= gain
            ng *= gain
            nb *= gain
        }

        nr = clamp(nr, 0.34, 0.98)
        ng = clamp(ng, 0.28, 0.90)
        nb = clamp(nb, 0.22, 0.82)

        let result = UIColor(red: nr, green: ng, blue: nb, alpha: 1)
        smoothedSkinColor = result
        return result
    }

    private func averageColor(in rect: CGRect, image: CIImage) -> UIColor? {
        guard let areaAvg = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: image,
            kCIInputExtentKey: CIVector(cgRect: rect)
        ])?.outputImage else {
            return nil
        }

        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(areaAvg,
                         toBitmap: &pixel,
                         rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8,
                         colorSpace: CGColorSpaceCreateDeviceRGB())

        return UIColor(red: CGFloat(pixel[0]) / 255.0,
                       green: CGFloat(pixel[1]) / 255.0,
                       blue: CGFloat(pixel[2]) / 255.0,
                       alpha: 1.0)
    }

    private func makeFeatureMap(face: FaceLandmarkResult,
                                imageSize: CGSize) -> [LandmarkFeatureKind: [CGPoint]] {
        var map: [LandmarkFeatureKind: [CGPoint]] = [:]
        for feature in face.features {
            let points = feature.points.map { convert($0, faceBox: face.boundingBox, imageSize: imageSize) }
            map[feature.kind] = points
        }
        return map
    }

    private func convert(_ point: CGPoint, faceBox: CGRect, imageSize: CGSize) -> CGPoint {
        let x = (faceBox.origin.x + point.x * faceBox.width) * imageSize.width
        let y = (faceBox.origin.y + point.y * faceBox.height) * imageSize.height
        return CGPoint(x: x, y: y)
    }

    private func convertBoundingBox(_ boundingBox: CGRect, imageSize: CGSize) -> CGRect {
        CGRect(x: boundingBox.origin.x * imageSize.width,
               y: boundingBox.origin.y * imageSize.height,
               width: boundingBox.width * imageSize.width,
               height: boundingBox.height * imageSize.height)
    }

    private func center(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { p, c in CGPoint(x: p.x + c.x, y: p.y + c.y) }
        let n = CGFloat(points.count)
        return CGPoint(x: sum.x / n, y: sum.y / n)
    }

    private func bounds(of points: [CGPoint]) -> CGRect {
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 0
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 0
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func orderedContourPoints(from points: [CGPoint]) -> [CGPoint] {
        guard points.count > 2, let c = center(of: points) else { return points }
        return points.sorted { a, b in
            let aa = atan2(a.y - c.y, a.x - c.x)
            let bb = atan2(b.y - c.y, b.x - c.x)
            return aa < bb
        }
    }

    private func convexHull(of points: [CGPoint]) -> [CGPoint] {
        let unique = Array(Set(points.map { "\($0.x),\($0.y)" })).compactMap { key -> CGPoint? in
            let comps = key.split(separator: ",")
            guard comps.count == 2,
                  let x = Double(comps[0]),
                  let y = Double(comps[1]) else { return nil }
            return CGPoint(x: CGFloat(x), y: CGFloat(y))
        }
        guard unique.count > 2 else { return points }

        let sorted = unique.sorted { a, b in
            if a.x == b.x { return a.y < b.y }
            return a.x < b.x
        }

        func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }

        var lower: [CGPoint] = []
        for p in sorted {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }

        var upper: [CGPoint] = []
        for p in sorted.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }

        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    private func dominantAxisAngle(for points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }
        var bestI = 0
        var bestJ = 1
        var maxDistanceSquared: CGFloat = -1
        for i in 0..<(points.count - 1) {
            for j in (i + 1)..<points.count {
                let dx = points[j].x - points[i].x
                let dy = points[j].y - points[i].y
                let d2 = dx * dx + dy * dy
                if d2 > maxDistanceSquared {
                    maxDistanceSquared = d2
                    bestI = i
                    bestJ = j
                }
            }
        }
        let a = points[bestI]
        let b = points[bestJ]
        return atan2(b.y - a.y, b.x - a.x)
    }

    private func axisAngleFromMedianLine(cachedPoints: [LandmarkFeatureKind: [CGPoint]]) -> CGFloat {
        if let median = cachedPoints[.medianLine], let first = median.first, let last = median.last {
            let angle = atan2(last.y - first.y, last.x - first.x)
            if angle.isFinite { return angle }
        }
        return .pi * 0.5
    }

    private func closedSmoothPath(from points: [CGPoint]) -> UIBezierPath {
        let path = UIBezierPath()
        guard points.count > 2 else { return path }
        path.move(to: points[0])
        for index in 1...points.count {
            let previous = points[(index - 1) % points.count]
            let current = points[index % points.count]
            let mid = CGPoint(x: (previous.x + current.x) * 0.5,
                              y: (previous.y + current.y) * 0.5)
            path.addQuadCurve(to: mid, controlPoint: previous)
        }
        path.close()
        return path
    }

    private func closedPolygonPath(from points: [CGPoint]) -> UIBezierPath {
        let path = UIBezierPath()
        guard points.count > 2 else { return path }
        path.move(to: points[0])
        for i in 1..<points.count {
            path.addLine(to: points[i])
        }
        path.close()
        return path
    }

    private func maskImage(from path: UIBezierPath, extent: CGRect) -> CIImage? {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let width = Int(extent.width)
        let height = Int(extent.height)
        guard width > 0, height > 0 else { return nil }

        guard let ctx = CGContext(data: nil,
                                  width: width,
                                  height: height,
                                  bitsPerComponent: 8,
                                  bytesPerRow: width,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            return nil
        }

        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(extent)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.addPath(path.cgPath)
        ctx.fillPath()

        guard let cgMask = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgMask).cropped(to: extent)
    }

    private func ciColor(from color: UIColor, alpha: CGFloat) -> CIColor {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return CIColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private func clamp(_ value: CGFloat, _ minValue: CGFloat, _ maxValue: CGFloat) -> CGFloat {
        min(max(value, minValue), maxValue)
    }
}
