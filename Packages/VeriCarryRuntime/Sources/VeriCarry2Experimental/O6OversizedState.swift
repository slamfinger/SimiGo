import Foundation
import VeriCarryRuntimeContract

// O6 — Execution State × Oversized Model (design registered 2026-09-26).
//
// Layering (who owns what):
//   ExecutionContinuityCoordinator — identity/lineage/position/continuation
//                                    (sovereignty; unchanged from E-line)
//   OversizedSegmentedStateBackend — ExecutionStateBackend over a prefix
//                                    payload; releaseRepresentation IS the
//                                    oversized eviction (all segment weights
//                                    released, logical record survives)
//   OversizedSegmentedEngine       hosts this backend and owns the physical
//                                  segment machinery
//
// The E4 invariant under test at 41.76 GiB scale: an Execution State that
// had its segments evicted IS still the same Execution State.

// MARK: - Payload

public struct OversizedPrefixPayload: ExecutionRepresentationPayload, Equatable, Sendable {
  public let tokenPrefix: [Int]
  public init(tokenPrefix: [Int]) {
    self.tokenPrefix = tokenPrefix
  }
}


// MARK: - Oversized ExecutionStateBackend

public final class OversizedSegmentedStateBackend: ExecutionStateBackend, @unchecked Sendable {
  private let lock = NSLock()
  private var prefixes: [ExecutionID: [Int]] = [:]
  private var boundPositions: [ExecutionID: ExecutionPosition] = [:]
  /// Physical eviction hook (the oversized segment release), supplied by
  /// the app engine that hosts this backend.
  private let releaseAll: () throws -> Void

  init(releaseAll: @escaping () throws -> Void) {
    self.releaseAll = releaseAll
  }

  public func bind(executionID: ExecutionID, position: ExecutionPosition, prefix: [Int]) {
    lock.lock()
    defer { lock.unlock() }
    prefixes[executionID] = prefix
    boundPositions[executionID] = position
  }

  public func boundPrefix(
    for state: ExecutionStateHandle
  ) throws -> (prefix: [Int], position: ExecutionPosition) {
    lock.lock()
    defer { lock.unlock() }
    guard let prefix = prefixes[state.id], let bound = boundPositions[state.id] else {
      throw ExecutionStateBackendError.noBoundRepresentation(state.id)
    }
    guard bound == state.position else {
      throw ExecutionStateBackendError.representationPositionMismatch(
        executionID: state.id, bound: bound, logical: state.position)
    }
    return (prefix, bound)
  }

  public func consumeBinding(for state: ExecutionStateHandle) {
    lock.lock()
    defer { lock.unlock() }
    prefixes[state.id] = nil
    boundPositions[state.id] = nil
  }

  /// I-L3 authority: the token-level fact of the CURRENT physical binding —
  /// the bound prefix's length, verified to be bound at exactly `position`.
  /// This is the ledger's cross-check source: the value comes from the
  /// backend's own binding record, never from the caller's local copy.
  public func boundPrefixLength(
    executionID: ExecutionID, position: ExecutionPosition
  ) throws -> Int {
    lock.lock()
    defer { lock.unlock() }
    guard let prefix = prefixes[executionID], let bound = boundPositions[executionID] else {
      throw ExecutionStateBackendError.noBoundRepresentation(executionID)
    }
    guard bound == position else {
      throw ExecutionStateBackendError.representationPositionMismatch(
        executionID: executionID, bound: bound, logical: position)
    }
    return prefix.count
  }

  public func captureRepresentation(
    for state: ExecutionStateHandle
  ) async throws -> ExecutionRepresentation {
    let (prefix, bound) = lock.withLock {
        (prefixes[state.id], boundPositions[state.id])
    }
    guard let prefix, let bound else {
      throw ExecutionStateBackendError.noBoundRepresentation(state.id)
    }
    guard bound == state.position else {
      throw ExecutionStateBackendError.representationPositionMismatch(
        executionID: state.id, bound: bound, logical: state.position)
    }
    return ExecutionRepresentation(
      executionID: state.id, position: state.position,
      payload: OversizedPrefixPayload(tokenPrefix: prefix))
  }

  public func deriveRepresentation(
    from parent: ExecutionRepresentation, for child: ExecutionStateHandle
  ) async throws -> ExecutionRepresentation {
    // Registered gap G-1: direct backend calls must fail closed exactly like
    // coordinator-driven forks, instead of relying on coordinator masking. A
    // child may only derive from a parent bound at the same logical position.
    guard parent.position == child.position else {
      throw ExecutionStateBackendError.representationPositionMismatch(
        executionID: child.id, bound: parent.position, logical: child.position)
    }
    guard let parentPayload = parent.payload as? OversizedPrefixPayload else {
      throw ExecutionStateBackendError.foreignRepresentationPayload(parent.executionID)
    }
    let payload = OversizedPrefixPayload(tokenPrefix: parentPayload.tokenPrefix)
    bind(executionID: child.id, position: child.position, prefix: payload.tokenPrefix)
    return ExecutionRepresentation(
      executionID: child.id, position: child.position, payload: payload)
  }

  public func restoreRepresentation(_ representation: ExecutionRepresentation) async throws {
    guard let payload = representation.payload as? OversizedPrefixPayload else {
      throw ExecutionStateBackendError.foreignRepresentationPayload(representation.executionID)
    }
    bind(
      executionID: representation.executionID, position: representation.position,
      prefix: payload.tokenPrefix)
  }

  /// The oversized eviction: release every segment's weights, then drop
  /// the prefix binding. A stale representation snapshot is a no-op: it
  /// must not evict a newer live binding. ORDER IS THE ATOMICITY
  /// CONTRACT (review: backend physical atomicity): the foreign-payload
  /// guard throws before ANY mutation, the fallible physical release runs
  /// FIRST — a failure leaves the binding INTACT and retryable — and the
  /// infallible binding cleanup commits last only if still current. The
  /// logical Execution State survives either way (E4 invariant at segment
  /// granularity).
  public func releaseRepresentation(_ representation: ExecutionRepresentation) async throws {
    guard representation.payload is OversizedPrefixPayload else {
      throw ExecutionStateBackendError.foreignRepresentationPayload(representation.executionID)
    }
    let isCurrent = lock.withLock {
        boundPositions[representation.executionID] == representation.position
    }
    guard isCurrent else { return }
    try releaseAll()
    lock.withLock {
      if boundPositions[representation.executionID] == representation.position {
        prefixes[representation.executionID] = nil
        boundPositions[representation.executionID] = nil
      }
    }
  }
}
