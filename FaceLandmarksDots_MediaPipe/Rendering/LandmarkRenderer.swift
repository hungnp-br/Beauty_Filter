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
    private var smoothedSkinColor = UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
    private var activeSkinSamplePoints: [CGPoint] = []
    // PERF TUNE (easy revert): reduce skin-color sampling frequency.
    private var renderFrameCounter: Int = 0
    private var cachedSampledSkinColor = UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
    private let skinSampleIntervalFrames: Int = 4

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
                     sourceImage: baseCGImage,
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
                      sourceImage: CGImage,
                      imageSize: CGSize,
                      dotSize: CGFloat,
                      showBoundingBox: Bool,
                      showFeatureLines: Bool,
                      showFullMesh: Bool,
                      in cg: CGContext) {
        renderFrameCounter &+= 1
        activeSkinSamplePoints.removeAll(keepingCapacity: true)
        let box = convertBoundingBox(face.boundingBox, imageSize: imageSize)
        let unifiedSkinColor = stableSkinColor(around: box, sourceImage: sourceImage)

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
        let faceAxisAngle = axisAngleFromMedianLine(cachedPoints: cachedPoints)
        let horizontalToFaceAxis = faceAxisAngle - (.pi * 0.5)

        var foreheadMouthOuter: [CGPoint]?
        var foreheadMouthInner: [CGPoint]?

        let lipsPoints = (cachedPoints[.outerLips] ?? []) + (cachedPoints[.innerLips] ?? [])
        concealFeatureRegion(points: lipsPoints,
                             skinColor: unifiedSkinColor,
                             expandX: 2,
                             expandY: 1.7,
                             centerSolidRadius: 0.56,
                             forcedAngle: horizontalToFaceAxis,
                             in: cg)
        if let outer = cachedPoints[.outerLips], let inner = cachedPoints[.innerLips],
           let mouthCenter = center(of: outer) {
            let coverOuter = outer.map { point in
                CGPoint(x: mouthCenter.x + (point.x - mouthCenter.x) * 1.14,
                        y: mouthCenter.y + (point.y - mouthCenter.y) * 1.12)
            }
            foreheadMouthOuter = coverOuter
            foreheadMouthInner = inner
        }

        concealFacialFeatures(cachedPoints: cachedPoints,
                              skinColor: unifiedSkinColor,
                              faceAxisAngle: faceAxisAngle,
                              in: cg)
        if let outer = foreheadMouthOuter, let inner = foreheadMouthInner {
            let bobbing = sin(CGFloat(CFAbsoluteTimeGetCurrent()) * 3.2) * (box.height * 0.03)
            drawMouthOnForehead(outer: outer,
                                inner: inner,
                                faceBox: box,
                                imageSize: imageSize,
                                sourceImage: sourceImage,
                                verticalOffset: bobbing,
                                in: cg)
        }
        if let leftEye = cachedPoints[.leftEye], let rightEye = cachedPoints[.rightEye] {
            let foreheadY = box.minY + box.height * 0.14
            drawFeatureOnForehead(sourcePoints: leftEye,
                                  targetCenter: CGPoint(x: box.minX + box.width * 0.38, y: foreheadY),
                                  scaleX: 1.45,
                                  scaleY: 1.45,
                                  sourceImage: sourceImage,
                                  imageSize: imageSize,
                                  in: cg)
            drawFeatureOnForehead(sourcePoints: rightEye,
                                  targetCenter: CGPoint(x: box.minX + box.width * 0.62, y: foreheadY),
                                  scaleX: 1.45,
                                  scaleY: 1.45,
                                  sourceImage: sourceImage,
                                  imageSize: imageSize,
                                  in: cg)
        }

        drawBlush(face: face, imageSize: imageSize, cachedPoints: cachedPoints, in: cg)

        drawSkinSampleMarkers(in: cg)

        for feature in face.features {
            if feature.kind == .outerLips || feature.kind == .innerLips {
                continue
            }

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

    private func concealFacialFeatures(cachedPoints: [LandmarkFeatureKind: [CGPoint]],
                                       skinColor: UIColor,
                                       faceAxisAngle: CGFloat,
                                       in cg: CGContext) {
        let horizontalToFaceAxis = faceAxisAngle - (.pi * 0.5)
        // One unified mask per side: eye + eyebrow together.
        let leftEyeBrow = (cachedPoints[.leftEye] ?? []) + (cachedPoints[.leftEyebrow] ?? [])
        let rightEyeBrow = (cachedPoints[.rightEye] ?? []) + (cachedPoints[.rightEyebrow] ?? [])
        concealFeatureRegion(points: leftEyeBrow,
                             skinColor: skinColor,
                             expandX: 1.64,
                             expandY: 1.92,
                             centerYOffsetRatio: -0.12,
                             forcedAngle: horizontalToFaceAxis,
                             in: cg)
        concealFeatureRegion(points: rightEyeBrow,
                             skinColor: skinColor,
                             expandX: 1.64,
                             expandY: 1.92,
                             centerYOffsetRatio: -0.12,
                             forcedAngle: horizontalToFaceAxis,
                             in: cg)
        // Nose (combine nose + crest)
        let nosePoints = (cachedPoints[.nose] ?? []) + (cachedPoints[.noseCrest] ?? [])
        concealFeatureRegion(points: nosePoints,
                             skinColor: skinColor,
                             expandX: 0.88,
                             expandY: 4.10,
                             centerYOffsetRatio: -0.24,
                             forcedAngle: faceAxisAngle + (.pi * 0.5),
                             in: cg)
    }

    private func concealFeatureRegion(points: [CGPoint],
                                      skinColor: UIColor,
                                      expandX: CGFloat,
                                      expandY: CGFloat,
                                      centerYOffsetRatio: CGFloat = 0.0,
                                      centerSolidRadius: CGFloat = 0.40,
                                      forcedAngle: CGFloat? = nil,
                                      in cg: CGContext) {
        guard points.count > 2 else { return }
        guard let c = center(of: points) else { return }
        let b = bounds(of: points)
        guard b.width > 2, b.height > 2 else { return }

        let centerY = c.y + b.height * centerYOffsetRatio
        let drawCenter = CGPoint(x: c.x, y: centerY)
        let rect = CGRect(x: c.x - (b.width * expandX * 0.5),
                          y: centerY - (b.height * expandY * 0.5),
                          width: b.width * expandX,
                          height: b.height * expandY)
        let path = UIBezierPath(ovalIn: rect)
        let rotationAngle = forcedAngle ?? dominantAxisAngle(for: points)
        if abs(rotationAngle) > 0.0001 {
            let transform = CGAffineTransform(translationX: drawCenter.x, y: drawCenter.y)
                .rotated(by: rotationAngle)
                .translatedBy(x: -drawCenter.x, y: -drawCenter.y)
            path.apply(transform)
        }

        drawSoftRadialGradient(in: cg,
                               clipPath: path,
                               baseColor: skinColor,
                               centerSolidRadius: centerSolidRadius,
                               fadeEndRadius: 1.12,
                               gradientWidthRatio: 1.0,
                               gradientHeightRatio: 1.0,
                               gradientCenter: CGPoint(x: 0.5, y: 0.5))
    }

    private func dominantAxisAngle(for points: [CGPoint]) -> CGFloat {
        guard points.count > 1 else { return 0 }

        // Find the farthest pair to estimate the dominant orientation of this feature.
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

        let start = points[bestI]
        let end = points[bestJ]
        return atan2(end.y - start.y, end.x - start.x)
    }

    private func axisAngleFromMedianLine(cachedPoints: [LandmarkFeatureKind: [CGPoint]]) -> CGFloat {
        if let median = cachedPoints[.medianLine], let first = median.first, let last = median.last {
            let angle = atan2(last.y - first.y, last.x - first.x)
            if angle.isFinite { return angle }
        }
        return .pi * 0.5
    }

    private func drawSoftRadialGradient(in cg: CGContext,
                                        clipPath: UIBezierPath,
                                        baseColor: UIColor,
                                        centerSolidRadius: CGFloat,
                                        fadeEndRadius: CGFloat,
                                        gradientWidthRatio: CGFloat,
                                        gradientHeightRatio: CGFloat,
                                        gradientCenter: CGPoint) {
        let clampedCenter = min(max(centerSolidRadius, 0.0), 0.95)
        let clampedFade = max(fadeEndRadius, clampedCenter + 0.01)
        let bounds = clipPath.bounds
        let center = CGPoint(x: bounds.minX + bounds.width * gradientCenter.x,
                             y: bounds.minY + bounds.height * gradientCenter.y)
        let effectiveFade = min(clampedFade, 1.0)
        let clampedWidthRatio = max(gradientWidthRatio, 0.01)
        let clampedHeightRatio = max(gradientHeightRatio, 0.01)
        let radiusX = max(bounds.width * 0.5 * clampedWidthRatio * effectiveFade, 1.0)
        let radiusY = max(bounds.height * 0.5 * clampedHeightRatio * effectiveFade, 1.0)

        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        baseColor.getRed(&r, green: &g, blue: &b, alpha: &a)
        let centerColor = UIColor(red: r, green: g, blue: b, alpha: 1.0).cgColor
        let edgeColor = UIColor(red: r, green: g, blue: b, alpha: 0.0).cgColor
        let solidStop = min(max(clampedCenter / effectiveFade, 0.0), 0.98)

        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: [centerColor, centerColor, edgeColor] as CFArray,
                                        locations: [0.0, solidStop, 1.0]) else {
            return
        }

        cg.saveGState()
        // Solid center follows the real shape by scaling the same path toward its center.
        var solidTransform = CGAffineTransform(translationX: center.x, y: center.y)
            .scaledBy(x: clampedCenter, y: clampedCenter)
            .translatedBy(x: -center.x, y: -center.y)
        let solidPath = UIBezierPath(cgPath: clipPath.cgPath.copy(using: &solidTransform) ?? clipPath.cgPath)
        cg.setFillColor(centerColor)
        cg.addPath(solidPath.cgPath)
        cg.fillPath()
        cg.translateBy(x: center.x, y: center.y)
        cg.scaleBy(x: radiusX, y: radiusY)
        cg.drawRadialGradient(gradient,
                              startCenter: .zero,
                              startRadius: 0,
                              endCenter: .zero,
                              endRadius: 1.0,
                              options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        cg.restoreGState()
    }

    private func sampledSkinColor(around faceBounds: CGRect, sourceImage: CGImage) -> UIColor {
        let imageRect = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        // Forehead-center sampling zone:
        // Move lower than hairline and keep a compact central patch for stable skin tone.
        let sampleRect = CGRect(x: faceBounds.midX - faceBounds.width * 0.07,
                                y: faceBounds.minY + faceBounds.height * 0.12,
                                width: faceBounds.width * 0.14,
                                height: faceBounds.height * 0.09)
            .intersection(imageRect)
            .integral
        guard sampleRect.width > 1, sampleRect.height > 1 else {
            return UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
        }
        activeSkinSamplePoints.append(CGPoint(x: sampleRect.midX, y: sampleRect.midY))
        return averageColor(in: sampleRect, sourceImage: sourceImage)
            ?? UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0)
    }

    private func drawSkinSampleMarkers(in cg: CGContext) {
        guard !activeSkinSamplePoints.isEmpty else { return }
        cg.saveGState()
        for point in activeSkinSamplePoints {
            cg.setFillColor(UIColor.systemYellow.withAlphaComponent(0.95).cgColor)
            cg.fillEllipse(in: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
            cg.setStrokeColor(UIColor.black.withAlphaComponent(0.9).cgColor)
            cg.setLineWidth(1.5)
            cg.strokeEllipse(in: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
        }
        cg.restoreGState()
    }

    private func stableSkinColor(around mouthBounds: CGRect, sourceImage: CGImage) -> UIColor {
        let shouldResample = (renderFrameCounter % max(skinSampleIntervalFrames, 1)) == 0
        if shouldResample {
            cachedSampledSkinColor = normalizedMaskSkinColor(sampledSkinColor(around: mouthBounds, sourceImage: sourceImage))
        }
        let sampled = cachedSampledSkinColor

        var sr: CGFloat = 0
        var sg: CGFloat = 0
        var sb: CGFloat = 0
        var sa: CGFloat = 0
        sampled.getRed(&sr, green: &sg, blue: &sb, alpha: &sa)

        var pr: CGFloat = 0
        var pg: CGFloat = 0
        var pb: CGFloat = 0
        var pa: CGFloat = 0
        smoothedSkinColor.getRed(&pr, green: &pg, blue: &pb, alpha: &pa)

        // Limit per-frame jump to reduce flicker when lighting/noise changes abruptly.
        let maxStep: CGFloat = 0.03
        sr = clamp(sr, pr - maxStep, pr + maxStep)
        sg = clamp(sg, pg - maxStep, pg + maxStep)
        sb = clamp(sb, pb - maxStep, pb + maxStep)

        // Exponential smoothing keeps color stable while still adapting over time.
        let alpha: CGFloat = 0.14
        let nr = pr + (sr - pr) * alpha
        let ng = pg + (sg - pg) * alpha
        let nb = pb + (sb - pb) * alpha

        let result = normalizedMaskSkinColor(UIColor(red: nr, green: ng, blue: nb, alpha: 1.0))
        smoothedSkinColor = result
        return result
    }

    /// Keeps mask color in a safe brightness band so bad samples do not turn masks nearly black/white.
    private func normalizedMaskSkinColor(_ color: UIColor) -> UIColor {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)

        // Relative luminance in sRGB space.
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let minL: CGFloat = 0.44
        let maxL: CGFloat = 0.78

        var outR = r
        var outG = g
        var outB = b
        if luminance < minL {
            let gain = minL / max(luminance, 0.001)
            outR = min(outR * gain, 1.0)
            outG = min(outG * gain, 1.0)
            outB = min(outB * gain, 1.0)
        } else if luminance > maxL {
            let gain = maxL / luminance
            outR *= gain
            outG *= gain
            outB *= gain
        }

        // Keep channels in a natural skin-like range to avoid gray/black flicker.
        outR = clamp(outR, 0.34, 0.98)
        outG = clamp(outG, 0.28, 0.90)
        outB = clamp(outB, 0.22, 0.82)
        return UIColor(red: outR, green: outG, blue: outB, alpha: 1.0)
    }

    private func clamp(_ value: CGFloat, _ minValue: CGFloat, _ maxValue: CGFloat) -> CGFloat {
        min(max(value, minValue), maxValue)
    }

    private func averageColor(in rect: CGRect, sourceImage: CGImage) -> UIColor? {
        guard let cropped = sourceImage.cropping(to: rect) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let ctx = CGContext(data: &pixel,
                                  width: 1,
                                  height: 1,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 4,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UIColor(red: CGFloat(pixel[0]) / 255.0,
                       green: CGFloat(pixel[1]) / 255.0,
                       blue: CGFloat(pixel[2]) / 255.0,
                       alpha: 1.0)
    }

    private func averageNearestDistance(from source: [CGPoint], to target: [CGPoint]) -> CGFloat {
        guard !source.isEmpty, !target.isEmpty else { return 0 }
        let total = source.reduce(CGFloat.zero) { partial, point in
            let nearest = target.reduce(CGFloat.greatestFiniteMagnitude) { nearestDistance, candidate in
                let dx = point.x - candidate.x
                let dy = point.y - candidate.y
                return min(nearestDistance, sqrt(dx * dx + dy * dy))
            }
            return partial + nearest
        }
        return total / CGFloat(source.count)
    }

    private func drawBlush(face: FaceLandmarkResult,
                           imageSize: CGSize,
                           cachedPoints: [LandmarkFeatureKind: [CGPoint]],
                           in cg: CGContext) {
        let faceRect = convertBoundingBox(face.boundingBox, imageSize: imageSize)
        guard faceRect.width > 10, faceRect.height > 10 else { return }

        let leftEyeCenter = center(of: cachedPoints[.leftEye] ?? [])
        let rightEyeCenter = center(of: cachedPoints[.rightEye] ?? [])

        let fallbackY = faceRect.minY + faceRect.height * 0.62
        let leftCenter = CGPoint(
            x: leftEyeCenter?.x ?? (faceRect.minX + faceRect.width * 0.33),
            y: (leftEyeCenter?.y ?? fallbackY) + faceRect.height * 0.14
        )
        let rightCenter = CGPoint(
            x: rightEyeCenter?.x ?? (faceRect.minX + faceRect.width * 0.67),
            y: (rightEyeCenter?.y ?? fallbackY) + faceRect.height * 0.14
        )

        let radius = min(faceRect.width, faceRect.height) * 0.16
        drawSingleBlush(center: leftCenter, radius: radius, in: cg)
        drawSingleBlush(center: rightCenter, radius: radius, in: cg)
    }

    private func drawSingleBlush(center: CGPoint, radius: CGFloat, in cg: CGContext) {
        guard radius > 1 else { return }
        let innerColor = UIColor(red: 1.0, green: 0.68, blue: 0.78, alpha: 0.11).cgColor
        let outerColor = UIColor(red: 1.0, green: 0.77, blue: 0.85, alpha: 0.0).cgColor

        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: [innerColor, outerColor] as CFArray,
                                        locations: [0.0, 1.0]) else {
            return
        }

        cg.saveGState()
        cg.setBlendMode(.normal)
        cg.drawRadialGradient(gradient,
                              startCenter: center,
                              startRadius: 0,
                              endCenter: center,
                              endRadius: radius,
                              options: [.drawsAfterEndLocation])
        cg.restoreGState()
    }

    private func center(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { partial, point in
            CGPoint(x: partial.x + point.x, y: partial.y + point.y)
        }
        let count = CGFloat(points.count)
        return CGPoint(x: sum.x / count, y: sum.y / count)
    }

    private func concealOriginalMouth(outer: [CGPoint], in cg: CGContext) {
        guard outer.count > 3 else { return }
        let mouthBounds = bounds(of: outer)
        guard mouthBounds.width > 2, mouthBounds.height > 2 else { return }
        guard let mouthCenter = center(of: outer) else { return }

        // Expanded ellipse mask to fully hide the original mouth area.
        let ellipseRect = CGRect(x: mouthCenter.x - (mouthBounds.width * 0.80),
                                 y: mouthCenter.y - (mouthBounds.height * 0.88),
                                 width: mouthBounds.width * 1.60,
                                 height: mouthBounds.height * 1.76)
        let coverPath = UIBezierPath(ovalIn: ellipseRect)
        let coreColor = UIColor(red: 0.93, green: 0.77, blue: 0.67, alpha: 1.0).cgColor
        let edgeColor = UIColor(red: 0.93, green: 0.77, blue: 0.67, alpha: 0.0).cgColor

        cg.saveGState()
        cg.addPath(coverPath.cgPath)
        cg.clip()

        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [coreColor, edgeColor] as CFArray,
                                     locations: [0.0, 1.0]) {
            cg.setBlendMode(.normal)
            cg.drawRadialGradient(gradient,
                                  startCenter: mouthCenter,
                                  startRadius: 0,
                                  endCenter: mouthCenter,
                                  endRadius: max(ellipseRect.width, ellipseRect.height) * 0.50,
                                  options: [.drawsAfterEndLocation])
        }
        cg.restoreGState()
    }

    private func drawMouthOnForehead(outer: [CGPoint],
                                     inner: [CGPoint],
                                     faceBox: CGRect,
                                     imageSize: CGSize,
                                     sourceImage: CGImage,
                                     verticalOffset: CGFloat = 0,
                                     in cg: CGContext) {
        guard outer.count > 3 else { return }
        guard let mouthCenter = center(of: outer) else { return }

        let foreheadCenter = CGPoint(x: faceBox.midX,
                                     y: faceBox.minY + faceBox.height * 0.24 + verticalOffset)
        let translation = CGPoint(x: foreheadCenter.x - mouthCenter.x,
                                  y: foreheadCenter.y - mouthCenter.y)
        let scale: CGFloat = 1.0

        let translatedOuter = outer.map { point in
            CGPoint(x: foreheadCenter.x + (point.x - mouthCenter.x) * scale,
                    y: foreheadCenter.y + (point.y - mouthCenter.y) * scale)
        }
        let pastePath = closedSmoothPath(from: translatedOuter)

        cg.saveGState()
        cg.addPath(pastePath.cgPath)
        cg.clip()

        let drawRect = CGRect(x: translation.x,
                              y: translation.y,
                              width: imageSize.width,
                              height: imageSize.height)
        cg.setAlpha(0.96)
        cg.draw(sourceImage, in: drawRect)

        if let soften = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                   colors: [
                                    UIColor.white.withAlphaComponent(0.20).cgColor,
                                    UIColor.white.withAlphaComponent(0.0).cgColor
                                   ] as CFArray,
                                   locations: [0.0, 1.0]) {
            let radius = max(faceBox.width, faceBox.height) * 0.09
            cg.drawRadialGradient(soften,
                                  startCenter: foreheadCenter,
                                  startRadius: 0,
                                  endCenter: foreheadCenter,
                                  endRadius: radius,
                                  options: [])
        }

        cg.restoreGState()
    }

    private func drawFeatureOnForehead(sourcePoints: [CGPoint],
                                       targetCenter: CGPoint,
                                       scaleX: CGFloat,
                                       scaleY: CGFloat,
                                       sourceImage: CGImage,
                                       imageSize: CGSize,
                                       in cg: CGContext) {
        guard sourcePoints.count > 3 else { return }
        guard let sourceCenter = center(of: sourcePoints) else { return }

        let transformed = sourcePoints.map { point in
            CGPoint(x: targetCenter.x + (point.x - sourceCenter.x) * scaleX,
                    y: targetCenter.y + (point.y - sourceCenter.y) * scaleY)
        }
        let clipPath = closedSmoothPath(from: transformed)
        let translation = CGPoint(x: targetCenter.x - sourceCenter.x,
                                  y: targetCenter.y - sourceCenter.y)
        let drawRect = CGRect(x: translation.x,
                              y: translation.y,
                              width: imageSize.width,
                              height: imageSize.height)

        cg.saveGState()
        cg.addPath(clipPath.cgPath)
        cg.clip()
        cg.setAlpha(0.95)
        cg.draw(sourceImage, in: drawRect)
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
