#!/usr/bin/env python3
"""agent_prompt_probe — 用一份**真实客户端请求**判定：这个 agent 的置换点在哪。

换一个 Agent 不用改 SimiGo：抓一份它的请求，跑这个脚本，把结论写进
~/.simigo/prompt/agent_shapes.json 一条即可。脚本只读，不发请求、不写库。

用法:
    agent_prompt_probe.py <capture.json>          # 请求体 / {"body":…} / 消息数组
    agent_prompt_probe.py <capture.jsonl>         # 每行一条，取含 messages 的最后一条

判据（与 HTTPServerChat.digestSubstitutedMessages 同一套）:
  trunkEnd    第一条 role=user 的下标，之前全部原样保留
  head        第一条"真轮次"用户消息；若 [trunkEnd,head) 全是客户端注入块，head 前移到 trunkEnd
  need        最后一条非空 user，即当前问题
  span        [head, cut) 被摘要替换，cut = 最后一条真轮次之后的第一条
  prefix      稳定前缀 = [0, head)，字符数与 sha256；连续请求上不变才算成立
"""
import hashlib
import json
import os
import sys

PROFILES = os.path.expanduser("~/.simigo/prompt/agent_shapes.json")
DEFAULT_MARKERS = ["<environment_context>", "<system-reminder>"]


def markers():
    try:
        data = json.load(open(PROFILES))
    except Exception:
        return DEFAULT_MARKERS, ["(builtin)"]
    out, names = [], []
    for agent, entry in data.items():
        if agent == "replace" or not isinstance(entry, dict):
            continue
        for marker in entry.get("env_prefixes", []):
            if marker not in out:
                out.append(marker)
                names.append(agent)
    return (out or DEFAULT_MARKERS), (names or ["(builtin)"])


def text_of(message):
    content = message.get("content")
    if isinstance(content, list):
        return "".join(
            part.get("text", "") for part in content if isinstance(part, dict))
    return "" if content is None else str(content)


def load_messages(path):
    if path.endswith(".jsonl"):
        body = None
        for line in open(path):
            line = line.strip()
            if not line:
                continue
            try:
                record = json.loads(line)
            except Exception:
                continue
            candidate = record.get("body", record)
            if isinstance(candidate, str):
                try:
                    candidate = json.loads(candidate)
                except Exception:
                    continue
            if isinstance(candidate, dict) and (
                    candidate.get("messages") or candidate.get("input")):
                body = candidate
        data = body
    else:
        data = json.load(open(path))
        if isinstance(data, dict) and "body" in data:
            data = data["body"]
            if isinstance(data, str):
                data = json.loads(data)
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        return data.get("messages") or data.get("input") or []
    return []


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    messages = load_messages(sys.argv[1])
    if not messages:
        print("no messages found in %s" % sys.argv[1])
        return 1
    known, owners = markers()
    print("# %s  (%d messages)" % (sys.argv[1], len(messages)))
    print("# volatile markers: %s  from %s" % (known, owners))
    print()
    print("| # | role | chars | class | head |")
    print("|---|------|-------|-------|------|")
    classes = []
    for index, message in enumerate(messages):
        role = message.get("role", "?")
        text = text_of(message)
        body = text.lstrip()
        marker = next((m for m in known if body.startswith(m)), None)
        if role != "user":
            kind = role
        elif not body:
            kind = "empty-user"
        elif marker:
            kind = "injected"
        else:
            kind = "genuine"
        classes.append(kind)
        print("| %d | %s | %d | %s | %s |"
              % (index, role, len(text), kind, text[:46].replace("\n", " ")))
    users = [i for i, kind in enumerate(classes) if kind in ("injected", "genuine")]
    genuine = [i for i, kind in enumerate(classes) if kind == "genuine"]
    print()
    if not users:
        print("VERDICT: 没有 user 消息 —— 不是对话请求。")
        return 1
    trunk = users[0]
    if not genuine:
        print("VERDICT: user 消息全是客户端注入块 —— 没有可锚定的问题。")
        return 1
    head = trunk if all(classes[i] == "injected" for i in range(trunk, genuine[0])) \
        else genuine[0]
    need = genuine[-1]
    gap_blocked = [i for i in range(trunk, genuine[0]) if classes[i] not in ("injected",)]
    prefix_text = "\u001e".join(text_of(messages[i]) for i in range(0, head))
    sha = hashlib.sha256(prefix_text.encode("utf-8")).hexdigest()
    print("trunkEnd   = %d" % trunk)
    print("head       = %d  (%s)" % (head, "环境块被契约替换" if head == trunk
                                     else "保持原样：缺口里有非环境消息"))
    print("need       = %d  (当前问题)" % need)
    print("span       = [%d,%d)  替换 %d 条" % (head, need, max(0, need - head)))
    print("prefix     = %d 条 / %d 字符 / sha=%s"
          % (head, len(prefix_text), sha[:16]))
    if gap_blocked:
        print("BLOCKER    : [%d,%d) 里有非环境消息 %s —— head 无法前移"
              % (trunk, genuine[0], gap_blocked))
    tail_volatile = [i for i in range(need, len(messages)) if classes[i] == "injected"]
    if tail_volatile:
        print("WARN       : 当前问题之后仍有注入块 %s（会进 raw 尾）" % tail_volatile)
    print()
    print("下一步: 同一 session 连跑两轮，比对两次 prefix 的 sha 是否相同；")
    print("        相同 => 该 agent 的锚定成立，把它的 env_prefixes 写进 %s" % PROFILES)
    return 0


if __name__ == "__main__":
    sys.exit(main())
