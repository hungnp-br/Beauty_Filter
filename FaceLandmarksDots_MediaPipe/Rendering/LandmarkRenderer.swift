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
            drawLipMask(outer: outer, inner: inner, sourceImage: sourceImage, in: cg)
        }

        drawBlush(face: face, imageSize: imageSize, cachedPoints: cachedPoints, in: cg)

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

    /// This is the main reason for the new engine.
    /// Lip region = outer lip contour minus inner mouth contour from the dense MediaPipe mesh.
    /// No bounding box, no oval, no rectangle cosplaying as anatomy.
    private func drawLipMask(outer: [CGPoint], inner: [CGPoint], sourceImage: CGImage, in cg: CGContext) {
        guard outer.count > 3, inner.count > 3 else { return }
        guard let mouthCenter = center(of: outer) else { return }

        let expandedOuter = outer.map { point in
            CGPoint(x: mouthCenter.x + (point.x - mouthCenter.x) * 1.14,
                    y: mouthCenter.y + (point.y - mouthCenter.y) * 1.12)
        }
        let coreOuter = outer.map { point in
            CGPoint(x: mouthCenter.x + (point.x - mouthCenter.x) * 1.10,
                    y: mouthCenter.y + (point.y - mouthCenter.y) * 1.10)
        }
        let lipPath = closedSmoothPath(from: expandedOuter)
        let corePath = closedSmoothPath(from: coreOuter)

        let lipBounds = bounds(of: expandedOuter)
        var locations: [CGFloat] = []
        locations.reserveCapacity(151)
        for index in 0...100 {
            locations.append(CGFloat(index) / 100.0)
        }
        // Add 50 extra stops in the mid transition zone for smoother blending.
        for index in 0..<50 {
            let t = CGFloat(index) / 49.0
            locations.append(0.35 + (0.45 * t))
        }
        locations.sort()

        cg.saveGState()
        cg.setBlendMode(.normal)
        cg.addPath(lipPath.cgPath)
        cg.clip()

        let imageRect = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let sampleRect = lipBounds.insetBy(dx: -lipBounds.width * 0.18,
                                           dy: -lipBounds.height * 0.24).intersection(imageRect).integral
        if sampleRect.width > 1, sampleRect.height > 1 {
            let blurRadius = max(12, max(lipBounds.width, lipBounds.height) * 0.20)
            let blurred = CIImage(cgImage: sourceImage)
                .cropped(to: sampleRect)
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius])
                .cropped(to: sampleRect)
            if let blurredCG = context.createCGImage(blurred, from: sampleRect) {
                cg.draw(blurredCG, in: sampleRect)
            }
        }

        // Hard core fill so the mouth cavity disappears completely.
        let sampledSkin = stableSkinColor(around: lipBounds, sourceImage: sourceImage)
        let skinColor = sampledSkin.cgColor
        cg.saveGState()
        cg.addPath(corePath.cgPath)
        cg.clip()
        cg.setFillColor(skinColor)
        cg.fill(lipBounds)
        cg.restoreGState()

        var sr: CGFloat = 0
        var sg: CGFloat = 0
        var sb: CGFloat = 0
        var sa: CGFloat = 0
        sampledSkin.getRed(&sr, green: &sg, blue: &sb, alpha: &sa)

        var colors: [CGColor] = []
        colors.reserveCapacity(locations.count)
        for t in locations {
            let alpha = pow(1 - t, 1.65)
            colors.append(UIColor(red: sr, green: sg, blue: sb, alpha: alpha).cgColor)
        }

        // Ring blend: smoothly fade to clear near the outside for seamless integration.
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors as CFArray,
                                     locations: locations) {
            let center = CGPoint(x: lipBounds.midX, y: lipBounds.midY)
            let radius = max(lipBounds.width, lipBounds.height) * 0.62
            cg.drawRadialGradient(gradient,
                                  startCenter: center,
                                  startRadius: 0,
                                  endCenter: center,
                                  endRadius: radius,
                                  options: [])
        }

        cg.restoreGState()
    }

    private func sampledSkinColor(around mouthBounds: CGRect, sourceImage: CGImage) -> UIColor {
        let imageRect = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
        let strips = [
            CGRect(x: mouthBounds.minX - mouthBounds.width * 0.45,
                   y: mouthBounds.minY + mouthBounds.height * 0.12,
                   width: mouthBounds.width * 0.30,
                   height: mouthBounds.height * 0.76),
            CGRect(x: mouthBounds.maxX + mouthBounds.width * 0.15,
                   y: mouthBounds.minY + mouthBounds.height * 0.12,
                   width: mouthBounds.width * 0.30,
                   height: mouthBounds.height * 0.76),
            CGRect(x: mouthBounds.minX + mouthBounds.width * 0.20,
                   y: mouthBounds.maxY + mouthBounds.height * 0.12,
                   width: mouthBounds.width * 0.60,
                   height: mouthBounds.height * 0.34)
        ]

        var sumR: CGFloat = 0
        var sumG: CGFloat = 0
        var sumB: CGFloat = 0
        var count: CGFloat = 0
        for strip in strips {
            let rect = strip.intersection(imageRect).integral
            guard rect.width > 1, rect.height > 1 else { continue }
            guard let color = averageColor(in: rect, sourceImage: sourceImage) else { continue }
            var r: CGFloat = 0
            var g: CGFloat = 0
            var b: CGFloat = 0
            var a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            sumR += r
            sumG += g
            sumB += b
            count += 1
        }

        guard count > 0 else { return UIColor(red: 0.90, green: 0.76, blue: 0.68, alpha: 1.0) }
        return UIColor(red: sumR / count, green: sumG / count, blue: sumB / count, alpha: 1.0)
    }

    private func stableSkinColor(around mouthBounds: CGRect, sourceImage: CGImage) -> UIColor {
        let sampled = sampledSkinColor(around: mouthBounds, sourceImage: sourceImage)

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

        let result = UIColor(red: nr, green: ng, blue: nb, alpha: 1.0)
        smoothedSkinColor = result
        return result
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
                                     in cg: CGContext) {
        guard outer.count > 3 else { return }
        guard let mouthCenter = center(of: outer) else { return }

        let foreheadCenter = CGPoint(x: faceBox.midX, y: faceBox.minY + faceBox.height * 0.24)
        let translation = CGPoint(x: foreheadCenter.x - mouthCenter.x,
                                  y: foreheadCenter.y - mouthCenter.y)
        let scale: CGFloat = 0.94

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
