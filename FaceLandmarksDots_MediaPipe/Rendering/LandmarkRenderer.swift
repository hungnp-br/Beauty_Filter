import CoreGraphics
import CoreImage
import ImageIO
import UIKit

private struct FeatureRenderStyle {
    let subdivisions: Int
    let lineWidth: CGFloat
}

final class LandmarkRenderer {
    private let context = CIContext(options: [.useSoftwareRenderer: false])

    func render(pixelBuffer: CVPixelBuffer,
                orientation: CGImagePropertyOrientation,
                faces: [FaceLandmarkResult],
                dotSize: CGFloat,
                showBoundingBox: Bool,
                showFeatureLines: Bool,
                showFullMesh: Bool) -> CGImage? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let extent = ciImage.extent.integral
        guard let baseCGImage = context.createCGImage(ciImage, from: extent) else { return nil }

        let size = CGSize(width: extent.width, height: extent.height)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = true
        format.scale = 1

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.draw(baseCGImage, in: CGRect(origin: .zero, size: size))

            for face in faces {
                draw(face: face,
                     imageSize: size,
                     dotSize: dotSize,
                     showBoundingBox: showBoundingBox,
                     showFeatureLines: showFeatureLines,
                     showFullMesh: showFullMesh,
                     in: cg)
            }
        }

        return image.cgImage
    }

    private func draw(face: FaceLandmarkResult,
                      imageSize: CGSize,
                      dotSize: CGFloat,
                      showBoundingBox: Bool,
                      showFeatureLines: Bool,
                      showFullMesh: Bool,
                      in cg: CGContext) {
        let box = convertBoundingBox(face.boundingBox, imageSize: imageSize)

        if showBoundingBox {
            cg.setStrokeColor(UIColor.systemYellow.withAlphaComponent(0.9).cgColor)
            cg.setLineWidth(2)
            cg.stroke(box)
        }

        if showFullMesh {
            drawFullMesh(face.fullMeshPoints, imageSize: imageSize, dotSize: max(1, dotSize * 0.45), in: cg)
        }

        var cachedPoints: [LandmarkFeatureKind: [CGPoint]] = [:]
        for feature in face.features {
            let style = style(for: feature.kind)
            let basePoints = feature.points.map { convert($0, faceBox: face.boundingBox, imageSize: imageSize) }
            let points = catmullRomSample(basePoints,
                                          closed: shouldClose(feature.kind),
                                          samplesPerSegment: style.subdivisions)
            cachedPoints[feature.kind] = points
        }

        if let outer = cachedPoints[.outerLips], let inner = cachedPoints[.innerLips] {
            drawLipMask(outer: outer, inner: inner, in: cg)
        }

        for feature in face.features {
            let style = style(for: feature.kind)
            let color = color(for: feature.kind)
            let points = cachedPoints[feature.kind] ?? []
            guard !points.isEmpty else { continue }

            if showFeatureLines && points.count > 1 && feature.kind != .leftPupil && feature.kind != .rightPupil {
                color.withAlphaComponent(0.78).setStroke()
                drawSmoothPolyline(points,
                                   closed: shouldClose(feature.kind),
                                   lineWidth: style.lineWidth)
            }

            color.setFill()
            for point in points {
                let rect = CGRect(x: point.x - dotSize / 2,
                                  y: point.y - dotSize / 2,
                                  width: dotSize,
                                  height: dotSize)
                cg.fillEllipse(in: rect)
            }
        }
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

    private func drawFullMesh(_ points: [CGPoint], imageSize: CGSize, dotSize: CGFloat, in cg: CGContext) {
        cg.setFillColor(UIColor.systemPurple.withAlphaComponent(0.48).cgColor)
        for point in points {
            let px = point.x * imageSize.width
            let py = point.y * imageSize.height
            cg.fillEllipse(in: CGRect(x: px - dotSize * 0.5,
                                      y: py - dotSize * 0.5,
                                      width: dotSize,
                                      height: dotSize))
        }
    }

    /// This is the main reason for the new engine.
    /// Lip region = outer lip contour minus inner mouth contour from the dense MediaPipe mesh.
    /// No bounding box, no oval, no rectangle cosplaying as anatomy.
    private func drawLipMask(outer: [CGPoint], inner: [CGPoint], in cg: CGContext) {
        guard outer.count > 3, inner.count > 3 else { return }

        let lipPath = UIBezierPath()
        lipPath.append(closedSmoothPath(from: outer))

        if shouldUseInnerLipHole(inner: inner, outer: outer) {
            lipPath.append(closedSmoothPath(from: inner))
            lipPath.usesEvenOddFillRule = true
        }

        cg.saveGState()
        cg.setBlendMode(.normal)
        cg.setFillColor(UIColor.systemPink.withAlphaComponent(0.24).cgColor)
        cg.addPath(lipPath.cgPath)
        cg.drawPath(using: .eoFill)
        cg.restoreGState()
    }

    private func shouldUseInnerLipHole(inner: [CGPoint], outer: [CGPoint]) -> Bool {
        let innerBounds = bounds(of: inner)
        let outerBounds = bounds(of: outer)
        guard outerBounds.height > 0, outerBounds.width > 0 else { return false }

        let openness = innerBounds.height / outerBounds.height
        let widthRatio = innerBounds.width / outerBounds.width

        return openness > 0.045 && widthRatio > 0.20
    }

    private func catmullRomSample(_ points: [CGPoint], closed: Bool, samplesPerSegment: Int) -> [CGPoint] {
        guard points.count > 2, samplesPerSegment > 0 else { return points }

        let count = points.count
        let segmentCount = closed ? count : count - 1
        var sampled: [CGPoint] = []
        sampled.reserveCapacity(segmentCount * samplesPerSegment)

        for i in 0..<segmentCount {
            let p0 = point(at: i - 1, in: points, closed: closed)
            let p1 = point(at: i, in: points, closed: closed)
            let p2 = point(at: i + 1, in: points, closed: closed)
            let p3 = point(at: i + 2, in: points, closed: closed)

            for step in 0..<samplesPerSegment {
                let t = CGFloat(step) / CGFloat(samplesPerSegment)
                sampled.append(catmullRom(p0, p1, p2, p3, t: t))
            }
        }

        if !closed, let last = points.last {
            sampled.append(last)
        }

        return sampled
    }

    private func point(at index: Int, in points: [CGPoint], closed: Bool) -> CGPoint {
        if closed {
            let wrapped = (index % points.count + points.count) % points.count
            return points[wrapped]
        }
        let clamped = min(max(index, 0), points.count - 1)
        return points[clamped]
    }

    private func catmullRom(_ p0: CGPoint,
                            _ p1: CGPoint,
                            _ p2: CGPoint,
                            _ p3: CGPoint,
                            t: CGFloat) -> CGPoint {
        let t2 = t * t
        let t3 = t2 * t
        let x = 0.5 * ((2 * p1.x) +
                       (-p0.x + p2.x) * t +
                       (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2 +
                       (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
        let y = 0.5 * ((2 * p1.y) +
                       (-p0.y + p2.y) * t +
                       (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2 +
                       (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
        return CGPoint(x: x, y: y)
    }

    private func drawSmoothPolyline(_ points: [CGPoint], closed: Bool, lineWidth: CGFloat) {
        let path = UIBezierPath()
        path.lineWidth = lineWidth
        path.lineJoinStyle = .round
        path.lineCapStyle = .round

        if closed {
            path.append(closedSmoothPath(from: points))
        } else {
            drawOpenSmoothPath(points, path: path)
        }

        path.stroke()
    }

    private func drawOpenSmoothPath(_ points: [CGPoint], path: UIBezierPath) {
        guard let first = points.first else { return }
        guard points.count > 1 else {
            path.move(to: first)
            return
        }

        path.move(to: first)
        for index in 1..<points.count {
            let previous = points[index - 1]
            let current = points[index]
            let mid = CGPoint(x: (previous.x + current.x) * 0.5,
                              y: (previous.y + current.y) * 0.5)
            path.addQuadCurve(to: mid, controlPoint: previous)
        }

        if let last = points.last {
            path.addLine(to: last)
        }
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

    private func bounds(of points: [CGPoint]) -> CGRect {
        let minX = points.map(\.x).min() ?? 0
        let maxX = points.map(\.x).max() ?? 0
        let minY = points.map(\.y).min() ?? 0
        let maxY = points.map(\.y).max() ?? 0
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func style(for kind: LandmarkFeatureKind) -> FeatureRenderStyle {
        switch kind {
        case .nose, .noseCrest, .medianLine:
            return FeatureRenderStyle(subdivisions: 4, lineWidth: 1.8)
        case .innerLips, .outerLips:
            return FeatureRenderStyle(subdivisions: 6, lineWidth: 2.0)
        case .leftEye, .rightEye:
            return FeatureRenderStyle(subdivisions: 4, lineWidth: 1.6)
        default:
            return FeatureRenderStyle(subdivisions: 2, lineWidth: 1.4)
        }
    }

    private func color(for kind: LandmarkFeatureKind) -> UIColor {
        switch kind {
        case .faceContour: return .systemYellow
        case .leftEye, .rightEye: return .systemGreen
        case .leftEyebrow, .rightEyebrow: return .systemCyan
        case .nose, .noseCrest, .medianLine: return .systemOrange
        case .outerLips, .innerLips: return .systemPink
        case .leftPupil, .rightPupil: return .white
        }
    }

    private func shouldClose(_ kind: LandmarkFeatureKind) -> Bool {
        switch kind {
        case .leftEye, .rightEye, .outerLips, .innerLips, .leftPupil, .rightPupil:
            return true
        default:
            return false
        }
    }
}
