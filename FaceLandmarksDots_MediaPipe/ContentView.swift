import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var viewModel = CameraViewModel()

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let image = viewModel.previewImage {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(x: -1,
                                     y: (viewModel.renderPipeline == .gpuExperiment || viewModel.renderPipeline == .gpuZoom) ? -1 : 1,
                                     anchor: .center)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                } else {
                    Color.black
                }

                TapCaptureView {
                    viewModel.requestDropAdvance()
                }
                .frame(width: proxy.size.width, height: proxy.size.height)

                if !viewModel.hasChosenMode {
                    VStack(spacing: 12) {
                        Button {
                            viewModel.renderPipeline = .gpuExperiment
                            viewModel.startGame(markModeChosen: true)
                        } label: {
                            Text("Start")
                                .font(.headline)
                                .padding(.horizontal, 28)
                                .padding(.vertical, 14)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            viewModel.renderPipeline = .gpuZoom
                            viewModel.startGame(markModeChosen: true)
                        } label: {
                            Text("Zoom")
                                .font(.headline)
                                .padding(.horizontal, 28)
                                .padding(.vertical, 14)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
        .onAppear {
            viewModel.renderPipeline = .gpuExperiment
            viewModel.start()
            viewModel.startGame()
        }
        .onDisappear { viewModel.stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("MediaPipe Face Mesh")
                    .font(.headline)
                Spacer()
                Text(viewModel.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }

            Picker("Pipeline", selection: $viewModel.renderPipeline) {
                ForEach(RenderPipelineCase.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 12) {
                Toggle("Bounding box", isOn: $viewModel.showBoundingBox)
                Toggle("Feature lines", isOn: $viewModel.showFeatureLines)
            }
            .font(.subheadline)

            Toggle("Full 478 mesh", isOn: $viewModel.showFullMesh)
                .font(.subheadline)

            VStack(alignment: .leading, spacing: 6) {
                Text("Dot size")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $viewModel.dotSize, in: 1...7, step: 1)
            }

            legend
        }
        .padding(16)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding()
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Legend")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                legendItem(color: .yellow, title: "Contour")
                legendItem(color: .green, title: "Eyes")
                legendItem(color: .cyan, title: "Brows")
                legendItem(color: .orange, title: "Nose")
                legendItem(color: .pink, title: "Mouth")
                legendItem(color: .white, title: "Iris")
            }
            .font(.caption2)
        }
    }

    private func legendItem(color: Color, title: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(title)
        }
    }
}

private struct TapCaptureView: UIViewRepresentable {
    let onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        let recognizer = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        recognizer.cancelsTouchesInView = false
        view.addGestureRecognizer(recognizer)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Coordinator: NSObject {
        private let onTap: () -> Void

        init(onTap: @escaping () -> Void) {
            self.onTap = onTap
        }

        @objc func handleTap() {
            print("[DROP][TAP_CAPTURE] recognizer fired")
            onTap()
        }
    }
}
