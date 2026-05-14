import Foundation

enum RenderPipelineCase: String, CaseIterable, Identifiable {
    case currentCPU = "CPU Current"
    case gpuExperiment = "GPU Experiment"

    var id: String { rawValue }
}
