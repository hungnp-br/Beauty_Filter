import AVFoundation
import CoreImage
import ImageIO
import SwiftUI
import UIKit

final class CameraViewModel: NSObject, ObservableObject {
    @Published var previewImage: CGImage?
    @Published var dotSize: Double = 3
    @Published var showBoundingBox = true
    @Published var showFeatureLines = true
    @Published var showFullMesh = false
    @Published var statusText = "Starting..."
    @Published var renderPipeline: RenderPipelineCase = .gpuExperiment
    @Published var isGameStarted = false
    @Published var hasChosenMode = false

    private var dropAdvanceToken: Int = 0
    private var gameStartToken: Int = 0
    private let dropAdvanceTokenLock = NSLock()
    private var lastBlinkTriggerTime: CFTimeInterval = 0
    private let blinkTriggerCooldown: CFTimeInterval = 0.45

    private let session = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "mediapipe.face.session")
    private let outputQueue = DispatchQueue(label: "mediapipe.face.output")

    private var detector: MediaPipeFaceLandmarkDetector?
    private let renderer = LandmarkRenderer()
    private let gpuExperimentRenderer = LandmarkRendererGPUExperiment()

    private var configured = false
    private var running = false
    private var lastPublishTime = CFAbsoluteTimeGetCurrent()

    private var lastStableFaces: [FaceLandmarkResult] = []
    private var lastStableFacesTime = CFAbsoluteTimeGetCurrent()
    private let faceHoldDuration: CFTimeInterval = 0.18
    // PERF TUNE (easy revert)
    private var lastRenderTime = CFAbsoluteTimeGetCurrent()
    private let minRenderInterval: CFTimeInterval = 1.0 / 120

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureIfNeededAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                guard granted else {
                    DispatchQueue.main.async { self.statusText = "Camera permission denied" }
                    return
                }
                self.configureIfNeededAndRun()
            }
        default:
            statusText = "Camera permission denied"
        }
    }

    func stop() {
        sessionQueue.async {
            guard self.running else { return }
            self.session.stopRunning()
            self.running = false
        }
    }

    func requestDropAdvance() {
        guard isGameStarted else { return }
        dropAdvanceTokenLock.lock()
        dropAdvanceToken &+= 1
        let token = dropAdvanceToken
        dropAdvanceTokenLock.unlock()
        print("[DROP][TAP] token=\(token)")
    }

    func startGame(markModeChosen: Bool = false) {
        dropAdvanceTokenLock.lock()
        gameStartToken &+= 1
        let startToken = gameStartToken
        dropAdvanceTokenLock.unlock()

        DispatchQueue.main.async {
            self.isGameStarted = true
            if markModeChosen {
                self.hasChosenMode = true
            }
        }
        print("[GAME][START] token=\(startToken)")
    }

    private func configureIfNeededAndRun() {
        sessionQueue.async {
            if !self.configured {
                self.configureSession()
            }
            guard self.configured, !self.running else { return }

            do {
                if self.detector == nil {
                    self.detector = try MediaPipeFaceLandmarkDetector(numFaces: 1)
                }
            } catch {
                DispatchQueue.main.async {
                    self.statusText = error.localizedDescription
                }
                return
            }

            self.session.startRunning()
            self.running = true
            DispatchQueue.main.async { self.statusText = "Running" }
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720

        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                   for: .video,
                                                   position: .front) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.statusText = "No front camera" }
            return
        }

        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                DispatchQueue.main.async { self.statusText = "Cannot add camera input" }
                return
            }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async { self.statusText = "Camera input error" }
            return
        }

        videoOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: outputQueue)

        guard session.canAddOutput(videoOutput) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.statusText = "Cannot add video output" }
            return
        }
        session.addOutput(videoOutput)

        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }

        session.commitConfiguration()
        configured = true
    }
}

extension CameraViewModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        autoreleasepool {
            guard let detector else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }

            // Keep detector and renderer using the same orientation. If the preview appears rotated on a device,
            // change both values together. Do not use mirrored orientations: MediaPipe does not support them.
            let mediaPipeOrientation: UIImage.Orientation = .up
            let renderOrientation: CGImagePropertyOrientation = .downMirrored

            let timestamp = timestampMilliseconds(from: sampleBuffer)
            let faces = detector.detect(sampleBuffer: sampleBuffer,
                                        orientation: mediaPipeOrientation,
                                        timestampMilliseconds: timestamp)

            let now = CFAbsoluteTimeGetCurrent()
            let facesForRender: [FaceLandmarkResult]
            if faces.isEmpty {
                let shouldReuseLastFace = !lastStableFaces.isEmpty && (now - lastStableFacesTime) <= faceHoldDuration
                facesForRender = shouldReuseLastFace ? lastStableFaces : []
            } else {
                lastStableFaces = faces
                lastStableFacesTime = now
                facesForRender = faces
            }

            // PERF TUNE (easy revert): render at ~30 FPS max.
            guard (now - lastRenderTime) >= minRenderInterval else { return }
            lastRenderTime = now

            if self.isGameStarted,
               let firstFace = facesForRender.first,
               self.isBlinkDetected(in: firstFace),
               (now - self.lastBlinkTriggerTime) > self.blinkTriggerCooldown {
                self.lastBlinkTriggerTime = now
                self.dropAdvanceTokenLock.lock()
                self.dropAdvanceToken &+= 1
                let token = self.dropAdvanceToken
                self.dropAdvanceTokenLock.unlock()
                print("[DROP][BLINK] token=\(token)")
            }

            let rendered: CGImage?
            switch self.renderPipeline {
            case .currentCPU:
                rendered = renderer.render(pixelBuffer: pixelBuffer,
                                           orientation: renderOrientation,
                                           faces: facesForRender,
                                           dotSize: CGFloat(self.dotSize),
                                           showBoundingBox: self.showBoundingBox,
                                           showFeatureLines: self.showFeatureLines,
                                           showFullMesh: self.showFullMesh)
            case .gpuExperiment, .gpuZoom:
                self.dropAdvanceTokenLock.lock()
                let tokenForFrame = self.dropAdvanceToken
                let startTokenForFrame = self.gameStartToken
                self.dropAdvanceTokenLock.unlock()
                if tokenForFrame != 0 {
                    print("[DROP][FRAME->GPU] token=\(tokenForFrame) faces=\(facesForRender.count)")
                }
                rendered = gpuExperimentRenderer.render(pixelBuffer: pixelBuffer,
                                                       orientation: renderOrientation,
                                                       faces: facesForRender,
                                                       dotSize: CGFloat(self.dotSize),
                                                       showBoundingBox: self.showBoundingBox,
                                                       showFeatureLines: self.showFeatureLines,
                                                       showFullMesh: self.showFullMesh,
                                                       gameStarted: self.isGameStarted,
                                                       gameStartToken: startTokenForFrame,
                                                       showStaticFaceParts: (self.renderPipeline == .gpuZoom),
                                                       advanceToken: tokenForFrame)
            }

            guard let rendered else { return }

            let shouldPublishStatus = now - lastPublishTime > 0.25

            DispatchQueue.main.async {
                self.previewImage = rendered
                if shouldPublishStatus {
                    self.lastPublishTime = now
                    let faceText = facesForRender.isEmpty ? "No face" : "Faces: \(facesForRender.count)"
                    self.statusText = "\(self.renderPipeline.rawValue) • \(faceText)"
                }
            }
        }
    }

    private func timestampMilliseconds(from sampleBuffer: CMSampleBuffer) -> Int {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if pts.isValid, !pts.seconds.isNaN, pts.seconds.isFinite {
            return Int(pts.seconds * 1000)
        }
        return Int(CFAbsoluteTimeGetCurrent() * 1000)
    }

    private func isBlinkDetected(in face: FaceLandmarkResult) -> Bool {
        guard let leftEye = face.features.first(where: { $0.kind == .leftEye })?.points,
              let rightEye = face.features.first(where: { $0.kind == .rightEye })?.points,
              !leftEye.isEmpty, !rightEye.isEmpty else {
            return false
        }

        func openness(_ points: [CGPoint]) -> CGFloat {
            guard let minY = points.map(\.y).min(),
                  let maxY = points.map(\.y).max(),
                  let minX = points.map(\.x).min(),
                  let maxX = points.map(\.x).max() else {
                return 1
            }
            let h = maxY - minY
            let w = max(maxX - minX, 0.0001)
            return h / w
        }

        let leftOpen = openness(leftEye)
        let rightOpen = openness(rightEye)
        let threshold: CGFloat = 0.12
        return leftOpen < threshold && rightOpen < threshold
    }
}
