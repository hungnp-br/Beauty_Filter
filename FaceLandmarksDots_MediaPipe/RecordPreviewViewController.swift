import AVFoundation
import UIKit

final class RecordPreviewViewController: UIViewController {
    var onClose: (() -> Void)?
    private let videoURL: URL
    private let player: AVPlayer
    private let playerLayer = AVPlayerLayer()
    private var isPlaying = true

    private let closeButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Close", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        button.layer.cornerRadius = 16
        button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        return button
    }()

    private let playPauseButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Pause", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        button.layer.cornerRadius = 16
        button.contentEdgeInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        return button
    }()

    init(videoURL: URL) {
        self.videoURL = videoURL
        self.player = AVPlayer(url: videoURL)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        view.layer.addSublayer(playerLayer)

        view.addSubview(closeButton)
        view.addSubview(playPauseButton)

        closeButton.addTarget(self, action: #selector(handleClose), for: .touchUpInside)
        playPauseButton.addTarget(self, action: #selector(handlePlayPause), for: .touchUpInside)

        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            closeButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),

            playPauseButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            playPauseButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(loopVideo),
            name: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem
        )
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        playerLayer.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isPlaying = true
        playPauseButton.setTitle("Pause", for: .normal)
        player.play()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        player.pause()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func loopVideo() {
        player.seek(to: .zero)
        if isPlaying {
            player.play()
        }
    }

    @objc private func handlePlayPause() {
        isPlaying.toggle()
        if isPlaying {
            playPauseButton.setTitle("Pause", for: .normal)
            player.play()
        } else {
            playPauseButton.setTitle("Play", for: .normal)
            player.pause()
        }
    }

    @objc private func handleClose() {
        onClose?()
        dismiss(animated: true)
    }
}
