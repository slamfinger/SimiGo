import Foundation
import MLX
import MLXHuggingFace
import MLXLMCommon
import MLXLLM
import MLXNN
import SimiGoRuntimeContract
import Tokenizers

/// O3-C′ — Streaming Forward for oversized models.
///
/// Executes the full 48-layer graph by streaming layer-group representations:
/// per segment — materialize the group's switch_mlp tensors from shards, run
/// that segment's layers, release the group. Residency is monitored after
/// every segment (capacity discipline), and the whole forward is run TWICE
/// to prove determinism through the release/re-materialize cycle.
///
/// Identity evidence:
/// D-I  the two streaming passes are token-identical (same prompt, same
///      greedy decode; pass 2 runs after pass 1 released and re-materialized
///      every group);
/// L-I  the layer-graph output logits over the final hidden states checksum
///      identically across the two passes.
///
/// NOT a performance test.
public struct O3CSegmentRecord: Codable, Sendable {
    public let pass: Int
    public let segment: Int
    public let layers: String
    public let materializeSeconds: Double
    public let footprintAfterMaterializeGiB: Double
    public let swapAfterMaterializeGiB: Double
    public let releasedBytes: Int64
}

public struct O3CStreamingReport: Codable, Sendable {
    public let status: String
    public let boundary: String
    public let protocolVersion: String
    public let modelID: String
    public let modelType: String
    public let promptTokens: Int
    public let generatedTokens: Int
    public let generatedText: String
    public let segmentRecords: [O3CSegmentRecord]
    public let determinismIdentical: Bool
    public let logitsIdentical: Bool
    public let capacityHeldThroughout: Bool
    public let gauges: [O3CGauge]
    public let overallPass: Bool
}

public enum O3CError: Error, Equatable, Sendable {
    case invalidTensorIndex
}

/// O3-C″ diagnostic gauge: five-metric memory snapshot at one boundary.
public struct O3CGauge: Codable, Sendable {
    public let label: String
    public let pass: Int
    public let step: Int
    public let tMilliseconds: Int64
    public let mlxActiveBytes: Int64
    public let mlxCacheBytes: Int64
    public let mlxPeakBytes: Int64
    public let physFootprintBytes: Int64
    public let swapUsedBytes: Int64
}
