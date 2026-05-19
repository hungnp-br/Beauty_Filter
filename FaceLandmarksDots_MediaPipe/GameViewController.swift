import SwiftUI
import UIKit

final class GameViewController: UIViewController {
    private let viewModel = CameraViewModel()

    private let previewImageView: UIImageView = {
        let view = UIImageView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.contentMode = .scaleAspectFill
        view.backgroundColor = .black
        view.clipsToBounds = true
        return view
    }()

    private let tapCaptureView: UIView = {
        let view = UIView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = .clear
        return view
    }()

    private let startButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Start", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 20, weight: .semibold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        button.layer.cornerRadius = 24
        button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 28, bottom: 12, right: 28)
        return button
    }()

    private let zoomButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Zoom", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 20, weight: .semibold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        button.layer.cornerRadius = 24
        button.contentEdgeInsets = UIEdgeInsets(top: 12, left: 28, bottom: 12, right: 28)
        return button
    }()

    private var renderTimer: CADisplayLink?

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .black
        setupUI()
        setupActions()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        viewModel.renderPipeline = .gpuExperiment
        viewModel.start()
        viewModel.startGame()
        startRenderLoop()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopRenderLoop()
        viewModel.stop()
    }

    private func setupUI() {
        view.addSubview(previewImageView)
        view.addSubview(tapCaptureView)
        view.addSubview(startButton)
        view.addSubview(zoomButton)

        NSLayoutConstraint.activate([
            previewImageView.topAnchor.constraint(equalTo: view.topAnchor),
            previewImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            previewImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            previewImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            tapCaptureView.topAnchor.constraint(equalTo: view.topAnchor),
            tapCaptureView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tapCaptureView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tapCaptureView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            startButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            startButton.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -26),

            zoomButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            zoomButton.topAnchor.constraint(equalTo: startButton.bottomAnchor, constant: 12)
        ])
    }

    private func setupActions() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        tapCaptureView.addGestureRecognizer(tap)

        startButton.addTarget(self, action: #selector(handleStart), for: .touchUpInside)
        zoomButton.addTarget(self, action: #selector(handleZoom), for: .touchUpInside)
    }

    private func startRenderLoop() {
        guard renderTimer == nil else { return }
        let timer = CADisplayLink(target: self, selector: #selector(renderFrame))
        timer.add(to: .main, forMode: .common)
        renderTimer = timer
    }

    private func stopRenderLoop() {
        renderTimer?.invalidate()
        renderTimer = nil
    }

    @objc private func renderFrame() {
        if let cgImage = viewModel.previewImage {
            previewImageView.image = UIImage(cgImage: cgImage)
        }

        // Match the current SwiftUI behavior.
        let isGPU = (viewModel.renderPipeline == .gpuExperiment || viewModel.renderPipeline == .gpuZoom)
        previewImageView.transform = isGPU
            ? CGAffineTransform(scaleX: -1, y: -1)
            : CGAffineTransform(scaleX: -1, y: 1)

        let hideButtons = viewModel.hasChosenMode
        startButton.isHidden = hideButtons
        zoomButton.isHidden = hideButtons
    }

    @objc private func handleTap() {
        viewModel.requestDropAdvance()
    }

    @objc private func handleStart() {
        viewModel.renderPipeline = .gpuExperiment
        viewModel.startGame(markModeChosen: true)
    }

    @objc private func handleZoom() {
        viewModel.renderPipeline = .gpuZoom
        viewModel.startGame(markModeChosen: true)
    }

}

// Optional bridge for hosting this UIKit VC inside SwiftUI.
struct GameViewControllerContainer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> GameViewController {
        GameViewController()
    }

    func updateUIViewController(_ uiViewController: GameViewController, context: Context) {}
}
