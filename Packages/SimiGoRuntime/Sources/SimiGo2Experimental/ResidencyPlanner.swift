import Foundation

public struct ResidencyPlan: Equatable, Sendable {
    public let loadGroupIDs: Set<String>
    public let evictGroupIDs: Set<String>
    /// Non-empty when the required set alone exceeds the budget.
    public let overflowGroupIDs: Set<String>

    public var fitsBudget: Bool { overflowGroupIDs.isEmpty }
}

/// Pure planning layer. It does not load tensors, touch MLX, or mutate a model.
///
/// Only the always-resident core and the required set are kept resident; no
/// other group is retained on the planner's own initiative (contract R1.4 —
/// no hints must not invent additional demand).
public struct ExecutionResidencyPlanner: Sendable {
    private let inventory: LayerInventory

    public init(inventory: LayerInventory) {
        self.inventory = inventory
    }

    public func plan(
        currentResidentGroupIDs: Set<String>,
        requiredGroupIDs: Set<String>,
        budgetBytes: Int64
    ) throws -> ResidencyPlan {
        let lookup = Dictionary(uniqueKeysWithValues: inventory.groups.map { ($0.id, $0.byteCount) })
        let knownIDs = Set(lookup.keys)

        guard requiredGroupIDs.isSubset(of: knownIDs) else {
            throw PlannerError.unknownRequiredGroup
        }
        guard currentResidentGroupIDs.isSubset(of: knownIDs) else {
            throw PlannerError.unknownResidentGroup
        }

        let desired = requiredGroupIDs.union(inventory.groups.filter(\.alwaysResident).map(\.id))
        let desiredBytes = desired.reduce(Int64(0)) { $0 + (lookup[$1] ?? 0) }
        return ResidencyPlan(
            loadGroupIDs: desired.subtracting(currentResidentGroupIDs),
            evictGroupIDs: currentResidentGroupIDs.subtracting(desired),
            overflowGroupIDs: desiredBytes > budgetBytes ? desired : [])
    }

    public enum PlannerError: Error, Equatable, Sendable {
        case unknownRequiredGroup
        case unknownResidentGroup
    }
}
