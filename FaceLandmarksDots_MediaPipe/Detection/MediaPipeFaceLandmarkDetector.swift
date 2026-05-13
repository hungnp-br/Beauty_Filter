import CoreGraphics
import CoreMedia
import UIKit
import MediaPipeTasksVision

final class MediaPipeFaceLandmarkDetector {
    enum DetectorError: LocalizedError {
        case missingModel

        var errorDescription: String? {
            switch self {
            case .missingModel:
                return "Missing face_landmarker.task in app bundle. Run Scripts/download_face_landmarker_model.sh and add the model to Copy Bundle Resources."
            }
        }
    }

    private let faceLandmarker: FaceLandmarker
    private var lastTimestampMilliseconds = -1

    init(numFaces: Int = 1) throws {
        guard let modelPath = Bundle.main.path(forResource: "face_landmarker", ofType: "task") else {
            throw DetectorError.missingModel
        }

        let options = FaceLandmarkerOptions()
        options.baseOptions.modelAssetPath = modelPath
        options.runningMode = .video
        options.numFaces = numFaces
        options.minFaceDetectionConfidence = 0.35
        options.minFacePresenceConfidence = 0.35
        options.minTrackingConfidence = 0.3
        options.outputFaceBlendshapes = true
        options.outputFacialTransformationMatrixes = true

        self.faceLandmarker = try FaceLandmarker(options: options)
    }

    func detect(sampleBuffer: CMSampleBuffer,
                orientation: UIImage.Orientation,
                timestampMilliseconds: Int) -> [FaceLandmarkResult] {
        // Some devices / capture pipelines can report frame orientation differently.
        // If primary orientation misses, try a small fallback set before giving up.
        let orientationsToTry: [UIImage.Orientation] = [
            orientation,
            .up,
            .left,
            .right,
            .upMirrored,
            .leftMirrored,
            .rightMirrored
        ]

        for candidate in orientationsToTry {
            do {
                let mpImage = try MPImage(sampleBuffer: sampleBuffer, orientation: candidate)
                let timestamp = makeMonotonic(timestampMilliseconds)
                let result = try faceLandmarker.detect(videoFrame: mpImage,
                                                       timestampInMilliseconds: timestamp)
                let faces = MediaPipeFaceResultAdapter.adapt(result)
                if !faces.isEmpty {
                    return faces
                }
            } catch {
                continue
            }
        }

        return []
    }

    private func makeMonotonic(_ timestampMilliseconds: Int) -> Int {
        let next = max(timestampMilliseconds, lastTimestampMilliseconds + 1)
        lastTimestampMilliseconds = next
        return next
    }
}

private enum MediaPipeFaceResultAdapter {
    static func adapt(_ result: FaceLandmarkerResult) -> [FaceLandmarkResult] {
        result.faceLandmarks.compactMap { landmarks in
            guard landmarks.count >= 468 else { return nil }
            let points = landmarks.map { point in
                CGPoint(x: CGFloat(point.x), y: CGFloat(point.y))
            }

            let box = makeBoundingBox(from: points)
            guard box.width > 0.0001, box.height > 0.0001 else { return nil }

            let features = MediaPipeFaceMeshGroups.regionMap.compactMap { kind, indices -> LandmarkFeature? in
                let region = indices.compactMap { index -> CGPoint? in
                    guard points.indices.contains(index) else { return nil }
                    return normalize(points[index], inside: box)
                }
                guard !region.isEmpty else { return nil }
                return LandmarkFeature(kind: kind, points: region)
            }

            return FaceLandmarkResult(boundingBox: box,
                                      features: features,
                                      fullMeshPoints: points)
        }
    }

    private static func makeBoundingBox(from points: [CGPoint]) -> CGRect {
        let minX = max(0, points.map(\.x).min() ?? 0)
        let maxX = min(1, points.map(\.x).max() ?? 1)
        let minY = max(0, points.map(\.y).min() ?? 0)
        let maxY = min(1, points.map(\.y).max() ?? 1)

        let paddingX = (maxX - minX) * 0.04
        let paddingY = (maxY - minY) * 0.04

        let x = max(0, minX - paddingX)
        let y = max(0, minY - paddingY)
        let right = min(1, maxX + paddingX)
        let bottom = min(1, maxY + paddingY)

        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }

    private static func normalize(_ point: CGPoint, inside box: CGRect) -> CGPoint {
        CGPoint(x: (point.x - box.minX) / box.width,
                y: (point.y - box.minY) / box.height)
    }
}
