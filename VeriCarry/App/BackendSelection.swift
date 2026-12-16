import Foundation

/// Local model backend the product can start. Remote providers are not a
/// selection: an external agent brings its own model and settles through HTTP.
public enum BackendSelection: String, CaseIterable, Sendable {
    case mlx
    case llamaCpp
    case cloudAPI

    public var displayName: String {
        switch self {
        case .mlx: return "MLX"
        case .llamaCpp: return "LLaMA.cpp"
        case .cloudAPI: return "Cloud API"
        }
    }
}
