import SwiftUI

struct ContentView: View {
    @StateObject private var viewModel = CameraViewModel()

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { proxy in
                ZStack {
                    if let image = viewModel.previewImage {
                        Image(decorative: image, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                            .scaleEffect(x: -1,
                                         y: viewModel.renderPipeline == .gpuExperiment ? -1 : 1,
                                         anchor: .center)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .clipped()
                    } else {
                        Color.black
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .ignoresSafeArea()

            controls
        }
        .preferredColorScheme(.dark)
        .onAppear { viewModel.start() }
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
