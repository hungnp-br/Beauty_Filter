import AVFoundation
import CoreImage
import CoreVideo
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
    @Published var isVideoRecording = false
    @Published var isStoppingRecording = false
    @Published var debugTapToken: Int = 0

    private var dropAdvanceToken: Int = 0
    private var gameStartToken: Int = 0
    private let dropAdvanceTokenLock = NSLock()
    private var lastBlinkTriggerTime: CFTimeInterval = 0
    private let blinkTriggerCooldown: CFTimeInterval = 0.45
    private var lastLoggedFrameToken: Int = -1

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
    private var lastRenderTime = CFAbsoluteTimeGetCurrent()
    private let minRenderInterval: CFTimeInterval = 1.0 / 60.0

    private var assetWriter: AVAssetWriter?
    private var assetWriterInput: AVAssetWriterInput?
    private var assetWriterAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var recordingStartPTS: CMTime?
    private var recordedVideoURL: URL?
    private var stopRecordingRequested = false
    private var pendingStopCompletion: ((Result<URL, Error>) -> Void)?
    private var recordedFrameCount: Int = 0
    private var recordingFrameIndex: Int64 = 0
    private var recordingLastAppendedTime: CMTime = .invalid
    private let stopFastPathLock = NSLock()
    private var stopFastPathRequested = false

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
        guard isGameStarted else {
            print("[DROP][TAP][IGNORED] isGameStarted=false")
            return
        }
        dropAdvanceTokenLock.lock()
        dropAdvanceToken &+= 1
        let token = dropAdvanceToken
        dropAdvanceTokenLock.unlock()
        DispatchQueue.main.async {
            self.debugTapToken = token
            self.statusText = "Tap token: \(token)"
        }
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

    func resetAfterPreviewClosed() {
        dropAdvanceTokenLock.lock()
        dropAdvanceToken = 0
        dropAdvanceTokenLock.unlock()

        DispatchQueue.main.async {
            self.isGameStarted = false
            self.hasChosenMode = false
            self.isVideoRecording = false
            self.isStoppingRecording = false
            self.debugTapToken = 0
            self.statusText = "Running"
        }
    }

    func startRenderedVideoRecording() throws {
        if isVideoRecording {
            return
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mt_record_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outputURL)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        let width = 720
        let height = 1280
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true

        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: sourceAttributes
        )

        guard writer.canAdd(input) else {
            throw NSError(domain: "CameraViewModel", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
        }
        writer.add(input)

        assetWriter = writer
        assetWriterInput = input
        assetWriterAdaptor = adaptor
        recordingStartPTS = nil
        recordedVideoURL = outputURL
        stopRecordingRequested = false
        pendingStopCompletion = nil
        recordedFrameCount = 0
        recordingFrameIndex = 0
        recordingLastAppendedTime = .invalid
        stopFastPathLock.lock()
        stopFastPathRequested = false
        stopFastPathLock.unlock()

        DispatchQueue.main.async {
            self.isVideoRecording = true
            self.isStoppingRecording = false
            self.statusText = "Recording armed"
        }
    }

    func stopRenderedVideoRecording(completion: @escaping (Result<URL, Error>) -> Void) {
        guard isVideoRecording else {
            completion(.failure(NSError(domain: "CameraViewModel", code: -2, userInfo: [NSLocalizedDescriptionKey: "Recording has not started."])))
            return
        }

        DispatchQueue.main.async {
            self.isStoppingRecording = true
            self.statusText = "Stopping recording..."
        }
        stopFastPathLock.lock()
        stopFastPathRequested = true
        stopFastPathLock.unlock()

        outputQueue.async {
            if self.stopRecordingRequested {
                return
            }
            self.stopRecordingRequested = true
            self.pendingStopCompletion = completion
            print("[REC][STOP] requested")
            // Finalize immediately on the same serial queue instead of waiting
            // for the next captureOutput callback, which may be delayed.
            self.processPendingStopIfNeeded()
        }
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

    private func appendRenderedFrameToRecording(_ image: CGImage, presentationTime: CMTime) {
        guard isVideoRecording,
              let writer = assetWriter,
              let input = assetWriterInput,
              let adaptor = assetWriterAdaptor else { return }

        if writer.status == .unknown {
            if !writer.startWriting() {
                return
            }
            writer.startSession(atSourceTime: .zero)
            recordingStartPTS = presentationTime
        }

        guard writer.status == .writing else { return }
        guard input.isReadyForMoreMediaData else { return }
        guard let startPTS = recordingStartPTS else { return }
        var frameTime = CMTimeSubtract(presentationTime, startPTS)
        if !frameTime.isValid || frameTime < .zero {
            return
        }
        if recordingLastAppendedTime.isValid, frameTime <= recordingLastAppendedTime {
            frameTime = CMTimeAdd(recordingLastAppendedTime, CMTime(value: 1, timescale: 600))
        }
        guard let pool = adaptor.pixelBufferPool else { return }

        var maybeBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &maybeBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer = maybeBuffer else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }

        context.interpolationQuality = .high
        // Rotate 180 degrees to match on-screen orientation.
        let w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        context.translateBy(x: w, y: h)
        context.rotate(by: .pi)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        if adaptor.append(pixelBuffer, withPresentationTime: frameTime) {
            recordedFrameCount += 1
            recordingFrameIndex += 1
            recordingLastAppendedTime = frameTime
        }
    }

    private func processPendingStopIfNeeded() {
        guard stopRecordingRequested else { return }
        stopRecordingRequested = false

        guard let completion = pendingStopCompletion else { return }
        pendingStopCompletion = nil

        guard let writer = assetWriter,
              let input = assetWriterInput,
              let outputURL = recordedVideoURL else {
            DispatchQueue.main.async {
                self.isVideoRecording = false
                self.isStoppingRecording = false
                self.stopFastPathLock.lock()
                self.stopFastPathRequested = false
                self.stopFastPathLock.unlock()
                completion(.failure(NSError(domain: "CameraViewModel", code: -3, userInfo: [NSLocalizedDescriptionKey: "Recording writer not ready."])))
            }
            return
        }

        if writer.status == .unknown || recordedFrameCount == 0 {
            writer.cancelWriting()
            self.assetWriter = nil
            self.assetWriterInput = nil
            self.assetWriterAdaptor = nil
            self.recordingStartPTS = nil
            self.recordedVideoURL = nil
            self.recordedFrameCount = 0
            self.recordingFrameIndex = 0
            self.recordingLastAppendedTime = .invalid
            DispatchQueue.main.async {
                self.isVideoRecording = false
                self.isStoppingRecording = false
                self.stopFastPathLock.lock()
                self.stopFastPathRequested = false
                self.stopFastPathLock.unlock()
                self.statusText = "Record failed: no frame appended"
                completion(.failure(NSError(domain: "CameraViewModel", code: -5, userInfo: [NSLocalizedDescriptionKey: "No frame appended after start record."])))
            }
            return
        }

        if writer.status == .failed || writer.status == .cancelled {
            let err = writer.error ?? NSError(domain: "CameraViewModel", code: -6, userInfo: [NSLocalizedDescriptionKey: "Recording writer is not writable."])
            self.assetWriter = nil
            self.assetWriterInput = nil
            self.assetWriterAdaptor = nil
            self.recordingStartPTS = nil
            self.recordedVideoURL = nil
            self.recordedFrameCount = 0
            self.recordingFrameIndex = 0
            self.recordingLastAppendedTime = .invalid
            DispatchQueue.main.async {
                self.isVideoRecording = false
                self.isStoppingRecording = false
                self.stopFastPathLock.lock()
                self.stopFastPathRequested = false
                self.stopFastPathLock.unlock()
                completion(.failure(err))
            }
            return
        }

        input.markAsFinished()
        writer.finishWriting {
            let result: Result<URL, Error>
            if writer.status == .completed {
                result = .success(outputURL)
            } else {
                result = .failure(writer.error ?? NSError(domain: "CameraViewModel", code: -4, userInfo: [NSLocalizedDescriptionKey: "Failed to finish recording."]))
            }

            self.assetWriter = nil
            self.assetWriterInput = nil
            self.assetWriterAdaptor = nil
            self.recordingStartPTS = nil
            self.recordedVideoURL = nil
            self.recordedFrameCount = 0
            self.recordingFrameIndex = 0
            self.recordingLastAppendedTime = .invalid

            DispatchQueue.main.async {
                self.isVideoRecording = false
                self.isStoppingRecording = false
                self.stopFastPathLock.lock()
                self.stopFastPathRequested = false
                self.stopFastPathLock.unlock()
                completion(result)
            }
        }
    }
}

extension CameraViewModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        autoreleasepool {
            stopFastPathLock.lock()
            let shouldFastStop = stopFastPathRequested
            stopFastPathLock.unlock()
            if shouldFastStop {
                processPendingStopIfNeeded()
                return
            }

            guard let detector else { return }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }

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
                if tokenForFrame != self.lastLoggedFrameToken {
                    self.lastLoggedFrameToken = tokenForFrame
                    print("[DROP][FRAME_TOKEN] token=\(tokenForFrame) faces=\(facesForRender.count) started=\(self.isGameStarted) pipeline=\(self.renderPipeline.rawValue)")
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

            guard let rendered else {
                processPendingStopIfNeeded()
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid {
                appendRenderedFrameToRecording(rendered, presentationTime: pts)
            }
            processPendingStopIfNeeded()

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
