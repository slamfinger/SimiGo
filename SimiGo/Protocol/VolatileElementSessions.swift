import Foundation
import SimiGoRuntimeContract
import Synchronization

/// Volatile-element session memory: prior first-user fingerprint plus element keys.
///
/// One criterion: a mismatched first user question means another conversation, so
/// retained volatile records do not match the current prompt and are all deletable. Do not
/// invent a window ID: the window is ours, but the first question is what the client sent.
///
/// Stores state only; it does not decide retention. The render path deletes based on this
/// observation; the probe reads it too, so readings and mechanism see the same fact.
enum VolatileElementSessions {
    struct State {
        let firstUserSHA: String
        let liveKeys: Set<String>
        /// Characters the client's array carried on that request. The rebuild
        /// trigger is simigo's own render size (owner 2026-12-06), so the fork
        /// needs the size of the request the compaction replaced — not the
        /// client's history, which is a different ruler.
        let promptChars: Int
    }

    struct Observation {
        /// First user question changed or first seen: drop the whole volatile table.
        let firstUserChanged: Bool
        /// Previous request's element keys; nil on first sight, nothing to compare.
        let previousKeys: Set<String>?
        let previousFirstUserSHA: String?
        /// Previous request's prompt size in characters; nil on first sight.
        let previousPromptChars: Int?
    }

    /// FIFO cap: this is memory, not a database; evict the oldest entry when exceeded.
    private static let capacity = 512
    private static let lock = Mutex<[String: State]>([:])
    private static let order = Mutex<[String]>([])

    static func note(
        session: String, firstUserSHA: String, liveKeys: Set<String>,
        promptChars: Int = 0
    ) -> Observation {
        // A request with no assistant/tool element observes nothing about the
        // conversation, and side calls (titles, suggestions) arrive exactly like
        // that. Recording one would overwrite the conversation's fingerprint and
        // keys with an empty pair, so the next real turn reads "first user
        // changed" and drops the whole digest table. Skip the write.
        let observed = !liveKeys.isEmpty
        return lock.withLock { state -> Observation in
            let previous = state[session]
            guard observed else {
                return Observation(
                    firstUserChanged: false,
                    previousKeys: previous?.liveKeys,
                    previousFirstUserSHA: previous?.firstUserSHA,
                    previousPromptChars: previous?.promptChars)
            }
            state[session] = State(
                firstUserSHA: firstUserSHA, liveKeys: liveKeys,
                promptChars: promptChars)
            order.withLock { order in
                order.removeAll { $0 == session }
                order.append(session)
                while order.count > capacity, let oldest = order.first {
                    order.removeFirst()
                    state.removeValue(forKey: oldest)
                }
            }
            return Observation(
                firstUserChanged: previous.map { $0.firstUserSHA != firstUserSHA } ?? false,
                previousKeys: previous?.liveKeys,
                previousFirstUserSHA: previous?.firstUserSHA,
                previousPromptChars: previous?.promptChars)
        }
    }

    /// This request's first-user fingerprint: content of the first role=user entry in the
    /// client array. No user entry yields an empty string, which starts no conversation.
    static func firstUserSHA(in messages: [JSONValue]) -> String {
        for message in messages where message.object?["role"]?.string == "user" {
            return TurnDigestText.sourceSHA256(
                message.object?["content"]?.messageText ?? "")
        }
        return TurnDigestText.sourceSHA256("")
    }

    /// Test-only: clear memory so test cases do not contaminate each other.
    static func reset() {
        lock.withLock { $0.removeAll() }
        order.withLock { $0.removeAll() }
    }
}
