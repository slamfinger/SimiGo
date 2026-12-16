import Foundation
import VeriCarryRuntimeContract

// The production wiring of the settlement-consumption contract: the one
// native consumption transaction. `SettlementEntry.swift` keeps only the
// handler and the values the HTTP layer parses and reports.

// MARK: - Production adapter (carrier-neutral wiring)

/// The one native consumption authority. It is deliberately NOT named after a
/// carrier: the transaction it drives names no engine and never touches a KV,
/// so MLX and llama.cpp both wire this same handler.
func makeSettleConsumeHandler() -> SettlementConsumptionHandler {
    return { entry in
        try await MainActor.run {
            try ProducerIdentity.consumeSettlement(entry: entry)
        }
    }
}
