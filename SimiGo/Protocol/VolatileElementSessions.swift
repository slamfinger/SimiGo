import Foundation
import SimiGoRuntimeContract
import Synchronization

/// 易失元素的会话记忆：上一请求的「首个 user 问句」指纹，加上它当时的元素键集。
///
/// 判据只有一条（owner 2026-12-03）：**首个 user 问句对不上，就是另一段对话**，
/// 已保留的易失记录跟当前 prompt 毫无关系，全部可删。不造窗口 ID——窗口是
/// 我们编的，首个问句是客户端真发来的。
///
/// 这里只存状态，不判去留；删不删由渲染路径按这条观察决定。探针读同一份
/// 观察，于是「读数」和「机制」看到的是同一个事实，不会各算一套。
enum VolatileElementSessions {
    struct State {
        let firstUserSHA: String
        let liveKeys: Set<String>
    }

    struct Observation {
        /// 首个 user 问句变了（或本会话第一次见）：易失记录整表作废。
        let firstUserChanged: Bool
        /// 上一请求的元素键集；第一次见为 nil（第一次没有可比）。
        let previousKeys: Set<String>?
        let previousFirstUserSHA: String?
    }

    /// FIFO 上限：这是记忆不是数据库，超出就丢最旧的一条。
    private static let capacity = 512
    private static let lock = Mutex<[String: State]>([:])
    private static let order = Mutex<[String]>([])

    static func note(
        session: String, firstUserSHA: String, liveKeys: Set<String>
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
                    previousFirstUserSHA: previous?.firstUserSHA)
            }
            state[session] = State(
                firstUserSHA: firstUserSHA, liveKeys: liveKeys)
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
                previousFirstUserSHA: previous?.firstUserSHA)
        }
    }

    /// 本请求的「首个 user 问句」指纹：客户端数组里第一条 role=user 的正文。
    /// 数组里没有 user 就是空串——那也不是任何一段对话的开头。
    static func firstUserSHA(in messages: [JSONValue]) -> String {
        for message in messages where message.object?["role"]?.string == "user" {
            return TurnDigestText.sourceSHA256(
                message.object?["content"]?.messageText ?? "")
        }
        return TurnDigestText.sourceSHA256("")
    }

    /// 测试用：清空记忆，不让用例之间互相污染。
    static func reset() {
        lock.withLock { $0.removeAll() }
        order.withLock { $0.removeAll() }
    }
}
