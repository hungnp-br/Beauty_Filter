import Foundation

enum RenderPipelineCase: String, CaseIterable, Identifiable {
    case currentCPU = "CPU Current"
    case gpuExperiment = "GPU Experiment"
    case gpuZoom = "GPU Zoom"

    var id: String { rawValue }
}
