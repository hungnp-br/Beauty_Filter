import Combine
import UIKit

final class ContentViewController: UIViewController {
    private enum FilterMode {
        case drop
        case zoom

        var title: String {
            switch self {
            case .drop: return "Face Drop"
            case .zoom: return "Face Zoom"
            }
        }
    }

    private enum RecordDuration: Int, CaseIterable {
        case oneMinute = 60
        case twoMinutes = 120
        case threeMinutes = 180

        var title: String {
            switch self {
            case .oneMinute: return "1m"
            case .twoMinutes: return "2m"
            case .threeMinutes: return "3m"
            }
        }

        var seconds: Int { rawValue }
    }

    private let viewModel = CameraViewModel()
    private var cancellables = Set<AnyCancellable>()

    private var selectedDuration: RecordDuration = .twoMinutes {
        didSet { updateDurationSelectionUI() }
    }
    private var isRecordingSession = false
    private var recordElapsedSeconds = 0
    private var recordTimer: Timer?
    private var selectedFilterMode: FilterMode = .drop

    private let previewImageView: UIImageView = {
        let view = UIImageView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.backgroundColor = .black
        return view
    }()

    private let topLeftButton: UIButton = {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = UIColor.white.withAlphaComponent(0.85)
        button.layer.cornerRadius = 20
        button.setImage(UIImage(named: "ic_back") ?? UIImage(systemName: "arrow.left"), for: .normal)
        button.tintColor = .black
        return button
    }()

    private let soundButton: UIButton = {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle("Add sound", for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 20, weight: .semibold)
        button.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        button.layer.cornerRadius = 22
        button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 24, bottom: 10, right: 24)
        return button
    }()

    private let recordTimeLabel: UILabel = {
        let label = UILabel(frame: .zero)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 26, weight: .bold)
        label.textColor = .white
        label.text = "00:00 / 02:00"
        label.isHidden = true
        return label
    }()

    private let durationStack: UIStackView = {
        let stack = UIStackView(frame: .zero)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 26
        stack.alignment = .center
        return stack
    }()

    private let recordButtonContainer: UIView = {
        let view = UIView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = .clear
        return view
    }()

    private let recordButton: UIButton = {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = .clear
        button.layer.cornerRadius = 0
        button.layer.borderWidth = 0
        button.layer.borderColor = UIColor.clear.cgColor
        return button
    }()

    private let auxLeftButton: UIButton = {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.backgroundColor = UIColor.systemOrange
        button.layer.cornerRadius = 20
        button.setImage(UIImage(systemName: "wand.and.stars"), for: .normal)
        button.tintColor = .white
        return button
    }()

    private var durationButtons: [UIButton] = []

    private let filterPanelBackdrop: UIControl = {
        let view = UIControl(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        view.alpha = 0
        view.isHidden = true
        return view
    }()

    private let filterPanel: UIView = {
        let view = UIView(frame: .zero)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.backgroundColor = UIColor(white: 0.92, alpha: 1)
        view.layer.cornerRadius = 18
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        return view
    }()

    private let filterPanelTitle: UILabel = {
        let label = UILabel(frame: .zero)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = "Choose Filter"
        label.font = .systemFont(ofSize: 32, weight: .semibold)
        label.textAlignment = .center
        return label
    }()

    private let filterPanelCloseButton: UIButton = {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setImage(UIImage(systemName: "xmark"), for: .normal)
        button.tintColor = .black
        return button
    }()

    private let dropFilterButton = ContentViewController.makeFilterOptionButton(title: "Face Drop")
    private let zoomFilterButton = ContentViewController.makeFilterOptionButton(title: "Face Zoom")
    private var filterPanelBottomConstraint: NSLayoutConstraint?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupUI()
        bindViewModel()

        viewModel.renderPipeline = .gpuExperiment
        viewModel.start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if self.isMovingFromParent || self.isBeingDismissed {
            stopRecordTimer()
            viewModel.stop()
        }
    }

    private func setupUI() {
        view.addSubview(previewImageView)
        NSLayoutConstraint.activate([
            previewImageView.topAnchor.constraint(equalTo: view.topAnchor),
            previewImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            previewImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            previewImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTapAdvance))
        view.addGestureRecognizer(tap)

        topLeftButton.addTarget(self, action: #selector(handleBack), for: .touchUpInside)
        view.addSubview(topLeftButton)

        view.addSubview(soundButton)
        NSLayoutConstraint.activate([
            topLeftButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            topLeftButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            topLeftButton.widthAnchor.constraint(equalToConstant: 40),
            topLeftButton.heightAnchor.constraint(equalToConstant: 40),

            soundButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            soundButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            soundButton.heightAnchor.constraint(equalToConstant: 44)
        ])

        view.addSubview(recordTimeLabel)
        NSLayoutConstraint.activate([
            recordTimeLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            recordTimeLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24)
        ])

        setupDurationButtons()
        view.addSubview(durationStack)

        view.addSubview(recordButtonContainer)
        recordButton.addTarget(self, action: #selector(handleRecordTapped), for: .touchUpInside)
        recordButtonContainer.addSubview(recordButton)

        view.addSubview(auxLeftButton)
        auxLeftButton.addTarget(self, action: #selector(handleFilterButtonTapped), for: .touchUpInside)

        NSLayoutConstraint.activate([
            durationStack.bottomAnchor.constraint(equalTo: recordButtonContainer.topAnchor, constant: -24),
            durationStack.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            recordButtonContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -18),
            recordButtonContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            recordButtonContainer.widthAnchor.constraint(equalToConstant: 84),
            recordButtonContainer.heightAnchor.constraint(equalToConstant: 84),

            recordButton.centerXAnchor.constraint(equalTo: recordButtonContainer.centerXAnchor),
            recordButton.centerYAnchor.constraint(equalTo: recordButtonContainer.centerYAnchor),
            recordButton.widthAnchor.constraint(equalToConstant: 68),
            recordButton.heightAnchor.constraint(equalToConstant: 68),

            auxLeftButton.centerYAnchor.constraint(equalTo: recordButtonContainer.centerYAnchor),
            auxLeftButton.trailingAnchor.constraint(equalTo: recordButtonContainer.leadingAnchor, constant: -22),
            auxLeftButton.widthAnchor.constraint(equalToConstant: 40),
            auxLeftButton.heightAnchor.constraint(equalToConstant: 40)
        ])

        updateDurationSelectionUI()
        updateRecordButtonUI()
        setupFilterPanel()
        updateFilterSelectionUI()
    }

    private func setupFilterPanel() {
        view.addSubview(filterPanelBackdrop)
        view.addSubview(filterPanel)

        NSLayoutConstraint.activate([
            filterPanelBackdrop.topAnchor.constraint(equalTo: view.topAnchor),
            filterPanelBackdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            filterPanelBackdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            filterPanelBackdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            filterPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            filterPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            filterPanel.heightAnchor.constraint(equalToConstant: 260)
        ])
        filterPanelBottomConstraint = filterPanel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: 280)
        filterPanelBottomConstraint?.isActive = true

        filterPanelBackdrop.addTarget(self, action: #selector(hideFilterPanel), for: .touchUpInside)
        filterPanelCloseButton.addTarget(self, action: #selector(hideFilterPanel), for: .touchUpInside)
        dropFilterButton.addTarget(self, action: #selector(handleDropSelected), for: .touchUpInside)
        zoomFilterButton.addTarget(self, action: #selector(handleZoomSelected), for: .touchUpInside)

        filterPanel.addSubview(filterPanelTitle)
        filterPanel.addSubview(filterPanelCloseButton)
        filterPanel.addSubview(dropFilterButton)
        filterPanel.addSubview(zoomFilterButton)

        NSLayoutConstraint.activate([
            filterPanelCloseButton.leadingAnchor.constraint(equalTo: filterPanel.leadingAnchor, constant: 20),
            filterPanelCloseButton.topAnchor.constraint(equalTo: filterPanel.topAnchor, constant: 16),
            filterPanelCloseButton.widthAnchor.constraint(equalToConstant: 30),
            filterPanelCloseButton.heightAnchor.constraint(equalToConstant: 30),

            filterPanelTitle.topAnchor.constraint(equalTo: filterPanel.topAnchor, constant: 14),
            filterPanelTitle.centerXAnchor.constraint(equalTo: filterPanel.centerXAnchor),

            dropFilterButton.leadingAnchor.constraint(equalTo: filterPanel.leadingAnchor, constant: 26),
            dropFilterButton.topAnchor.constraint(equalTo: filterPanelTitle.bottomAnchor, constant: 24),
            dropFilterButton.widthAnchor.constraint(equalToConstant: 164),
            dropFilterButton.heightAnchor.constraint(equalToConstant: 126),

            zoomFilterButton.trailingAnchor.constraint(equalTo: filterPanel.trailingAnchor, constant: -26),
            zoomFilterButton.topAnchor.constraint(equalTo: filterPanelTitle.bottomAnchor, constant: 24),
            zoomFilterButton.widthAnchor.constraint(equalToConstant: 164),
            zoomFilterButton.heightAnchor.constraint(equalToConstant: 126)
        ])
    }

    private func setupDurationButtons() {
        RecordDuration.allCases.forEach { duration in
            let button = UIButton(type: .system)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.setTitle(duration.title, for: .normal)
            button.setTitleColor(.white, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 26, weight: .medium)
            button.tag = duration.rawValue
            button.addTarget(self, action: #selector(handleDurationTapped(_:)), for: .touchUpInside)
            durationButtons.append(button)
            durationStack.addArrangedSubview(button)
        }
    }

    private func bindViewModel() {
        viewModel.$previewImage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] image in
                guard let self else { return }
                if let image {
                    self.previewImageView.image = UIImage(cgImage: image)
                } else {
                    self.previewImageView.image = nil
                }
                self.updatePreviewTransform()
            }
            .store(in: &cancellables)

        viewModel.$renderPipeline
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updatePreviewTransform()
            }
            .store(in: &cancellables)

        viewModel.$isStoppingRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isStopping in
                guard let self else { return }
                if isStopping {
                    self.recordButton.isEnabled = false
                } else {
                    self.recordButton.isEnabled = true
                }
            }
            .store(in: &cancellables)
    }

    private func updatePreviewTransform() {
        let shouldFlipY = viewModel.renderPipeline == .gpuExperiment || viewModel.renderPipeline == .gpuZoom
        previewImageView.transform = CGAffineTransform(scaleX: -1, y: shouldFlipY ? -1 : 1)
    }

    private func updateDurationSelectionUI() {
        durationButtons.forEach { button in
            let isSelected = button.tag == selectedDuration.rawValue
            button.alpha = isSelected ? 1.0 : 0.7
            button.transform = isSelected ? CGAffineTransform(scaleX: 1.14, y: 1.14) : .identity
        }
        if !isRecordingSession {
            recordTimeLabel.text = "00:00 / \(formatTime(selectedDuration.seconds))"
        }
    }

    private func updateRecordButtonUI() {
        if isRecordingSession {
            let image = UIImage(named: "ic_stop") ?? UIImage(systemName: "stop.fill")
            recordButton.setImage(image, for: .normal)
            recordButton.tintColor = image == nil ? .white : .clear
            recordButton.backgroundColor = .clear
        } else {
            let image = UIImage(named: "ic_start")
            recordButton.setImage(image, for: .normal)
            recordButton.tintColor = image == nil ? .white : .clear
            recordButton.backgroundColor = .clear
        }
    }

    private func startVideoRecording(onSuccess: @escaping () -> Void) {
        do {
            try viewModel.startRenderedVideoRecording()
            onSuccess()
        } catch {
            showAlert(message: error.localizedDescription)
        }
    }

    private func stopVideoRecording() {
        viewModel.stopRenderedVideoRecording { [weak self] result in
            guard let self else { return }
            DispatchQueue.main.async {
                self.stopRecordTimer()
                switch result {
                case .success(let outputURL):
                    let previewVC = RecordPreviewViewController(videoURL: outputURL)
                    previewVC.modalPresentationStyle = .fullScreen
                    previewVC.onClose = { [weak self] in
                        self?.viewModel.resetAfterPreviewClosed()
                        self?.resetRecordingUIAfterPreview()
                    }
                    self.present(previewVC, animated: true)
                case .failure(let error):
                    self.resetRecordingUIAfterPreview()
                    self.showAlert(message: error.localizedDescription)
                }
            }
        }
    }

    private func startRecordTimer() {
        stopRecordTimer()
        recordElapsedSeconds = 0
        recordTimeLabel.text = "00:00 / \(formatTime(selectedDuration.seconds))"
        recordTimer = Timer.scheduledTimer(timeInterval: 1.0, target: self, selector: #selector(handleRecordTick), userInfo: nil, repeats: true)
    }

    private func stopRecordTimer() {
        recordTimer?.invalidate()
        recordTimer = nil
    }

    private func setRecordingOverlayVisible(_ visible: Bool) {
        topLeftButton.isHidden = visible
        soundButton.isHidden = visible
        durationStack.isHidden = visible
        auxLeftButton.isHidden = visible
        recordTimeLabel.isHidden = !visible
    }

    private func resetRecordingUIAfterPreview() {
        isRecordingSession = false
        updateRecordButtonUI()
        setRecordingOverlayVisible(false)
        recordElapsedSeconds = 0
        recordTimeLabel.text = "00:00 / \(formatTime(selectedDuration.seconds))"
    }

    private func formatTime(_ totalSeconds: Int) -> String {
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private func showAlert(message: String) {
        let alert = UIAlertController(title: "Record", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        present(alert, animated: true)
    }

    @objc private func handleTapAdvance() {
        viewModel.requestDropAdvance()
    }

    @objc private func handleBack() {
        navigationController?.popViewController(animated: true)
    }

    @objc private func handleFilterButtonTapped() {
        guard !isRecordingSession else { return }
        showFilterPanel()
    }

    @objc private func showFilterPanel() {
        filterPanelBackdrop.isHidden = false
        view.layoutIfNeeded()
        filterPanelBottomConstraint?.constant = 0
        UIView.animate(withDuration: 0.22) {
            self.filterPanelBackdrop.alpha = 1
            self.view.layoutIfNeeded()
        }
    }

    @objc private func hideFilterPanel() {
        filterPanelBottomConstraint?.constant = 280
        UIView.animate(withDuration: 0.2, animations: {
            self.filterPanelBackdrop.alpha = 0
            self.view.layoutIfNeeded()
        }, completion: { _ in
            self.filterPanelBackdrop.isHidden = true
        })
    }

    @objc private func handleDropSelected() {
        selectedFilterMode = .drop
        updateFilterSelectionUI()
        hideFilterPanel()
    }

    @objc private func handleZoomSelected() {
        selectedFilterMode = .zoom
        updateFilterSelectionUI()
        hideFilterPanel()
    }

    private func updateFilterSelectionUI() {
        switch selectedFilterMode {
        case .drop:
            viewModel.renderPipeline = .gpuExperiment
            dropFilterButton.layer.borderWidth = 3
            dropFilterButton.layer.borderColor = UIColor.white.cgColor
            zoomFilterButton.layer.borderWidth = 0
        case .zoom:
            viewModel.renderPipeline = .gpuZoom
            zoomFilterButton.layer.borderWidth = 3
            zoomFilterButton.layer.borderColor = UIColor.white.cgColor
            dropFilterButton.layer.borderWidth = 0
        }
    }

    @objc private func handleDurationTapped(_ sender: UIButton) {
        guard !isRecordingSession,
              let duration = RecordDuration(rawValue: sender.tag) else { return }
        selectedDuration = duration
    }

    @objc private func handleRecordTick() {
        guard isRecordingSession else { return }
        recordElapsedSeconds += 1
        recordTimeLabel.text = "\(formatTime(recordElapsedSeconds)) / \(formatTime(selectedDuration.seconds))"
        if recordElapsedSeconds >= selectedDuration.seconds {
            handleRecordTapped()
        }
    }

    @objc private func handleRecordTapped() {
        if isRecordingSession {
            stopVideoRecording()
            return
        }

        startVideoRecording { [weak self] in
            guard let self else { return }
            self.isRecordingSession = true
            self.updateFilterSelectionUI()
            self.viewModel.startGame(markModeChosen: true)
            self.updateRecordButtonUI()
            self.setRecordingOverlayVisible(true)
            self.startRecordTimer()
        }
    }

    private static func makeFilterOptionButton(title: String) -> UIButton {
        let button = UIButton(type: .custom)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setTitle(title, for: .normal)
        button.setTitleColor(.white, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 28, weight: .medium)
        button.backgroundColor = UIColor.systemPurple
        button.layer.cornerRadius = 24
        button.clipsToBounds = true
        return button
    }
}
