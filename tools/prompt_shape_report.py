#!/usr/bin/env python3
"""读 prompt_shape.jsonl，把「客户端数组在做什么」摊开看。

探针由 SimiGo/Protocol/PromptShapeProbe.swift 写：一条请求一行，只记形状
（项类型、角色、字符数、sha 前 8 位、折叠窗口、元素摘要增减），不记内容。

用法:
  tools/prompt_shape_report.py                     # 全量摘要 + 每个会话的时间线
  tools/prompt_shape_report.py --session 01a237    # 只看一个会话（前缀匹配）
  tools/prompt_shape_report.py --json              # 原始条目直出，给别的工具吃

判读口径（写在这里，免得下次又靠记忆）:
  prev_missing  = 上一请求里有、本请求没有的元素数（元素键口径）；
                   非 0 就是一次「客户端数组变小了」的实测。
  reset         = 首个 user 问句与上一请求不同（另一段对话）。真的时候
                   整张易失表作废，prev_missing 已无意义——先看 reset。
  tool_items    = 本请求里 function_call / function_call_output / custom_tool_* 的条数；
                   chat wire 上的 role=tool 也算（qoder/zcode 走这条线，
                   它们的工具结果只有 role，没有 type）；
                   从 >0 掉到 0 且 prev_missing > 0，才是「只留问题+结论」的候选。
  单看 prev_missing 不够：上下文压缩也会让它变大，要看 tool_items 同时归零。
"""
import argparse, collections, json, os, sys

DEFAULT = os.path.expanduser("~/.simigo/logs/prompt_shape.jsonl")
TOOL_KINDS = ("function_call", "function_call_output", "custom_tool_call",
              "custom_tool_call_output", "local_shell_call", "web_search_call")

def load(path):
    rows = []
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                continue
    return rows

def tool_items(rec):
    return sum(1 for it in rec.get("items", [])
               if it.get("kind") in ("tool_call", "tool_result")
               or it.get("kind") in TOOL_KINDS or it.get("role") == "tool")

def edges(rows):
    """依赖边：哪个调用（名字＋参数）→ 哪份结果（sha＋字数）→ 谁接着读它。

    只读形状。同一个 call_id 在多次请求里重复出现时只报一次；参数正文不进
    这里，只留前 120 字与 sha（见 PromptShapeProbe 的取舍）。
    """
    seen, out = set(), []
    for ridx, rec in enumerate(rows):
        calls = {}
        items = rec.get("items", [])
        for it in items:
            if it.get("kind") == "tool_call" and it.get("callID"):
                calls[it["callID"]] = it
        for pos, it in enumerate(items):
            if it.get("kind") not in ("tool_result",):
                continue
            # 老行没有 call_id（chat wire 的字段是 tool_call_id，第一版漏认）：
            # 退回到「紧挨着的上一个调用」，那是它在数组里的位置证据。
            call = calls.get(it.get("callID") or "")
            if call is None:
                call = next((c for c in reversed(items[:pos])
                             if c.get("kind") == "tool_call"), {})
            key = (call.get("callID") or pos, it.get("sha"))
            if key in seen:
                continue
            seen.add(key)
            head = call.get("argsHead") or "-"
            # 消费者是「下一请求里那个读它的 assistant」，不是同一数组里的下一条。
            nxt = next((x for r2 in rows[ridx + 1:ridx + 2]
                        for x in r2.get("items", [])
                        if x.get("role") == "assistant"), None)
            if nxt is None and pos + 1 < len(items):
                nxt = items[pos + 1]
            out.append({
                "call": call.get("callID") or it.get("callID"),
                "tool": call.get("name") or it.get("name") or "-",
                "args": (head[:60] + "…") if len(head) > 60 else head,
                "result_chars": it.get("chars", 0),
                "result_sha": it.get("sha"),
                "consumer": (f"#{nxt.get('index')} {nxt.get('role') or nxt.get('kind')}"
                             f" {nxt.get('sha') or '-'}") if nxt else "-",
            })
    return out

def timeline(rows):
    print(f"  {'#':>3} {'time':8} {'msgs':>5} {'user':>4} {'asst':>4} {'tool':>4} "
          f"{'chars':>9} {'fill%':>6} {'live':>5} {'repl':>5} {'drop':>5} "
          f"{'prevMiss':>8} {'rst':>4} window")
    for i, rec in enumerate(rows, 1):
        roles = rec.get("roles", {})
        ts = rec.get("ts", "")
        clock = ts[11:19] if len(ts) >= 19 else ts
        span = "-"
        if rec.get("windowStart") is not None:
            span = f"{rec['windowStart']}..{rec['windowEnd']}"
        pm = rec.get("prevMissing")
        win = rec.get("windowTokens")
        fill = f"{rec.get('chars', 0) / (win * 2.0) * 100:.3f}" if win else "-"
        print(f"  {i:>3} {clock:8} {rec.get('messages',0):>5} "
              f"{roles.get('user',0):>4} {roles.get('assistant',0):>4} {tool_items(rec):>4} "
              f"{rec.get('chars',0):>9} {fill:>6} {rec.get('liveElements',0):>5} "
              f"{rec.get('replaced',0):>5} {rec.get('dropped',0):>5} "
              f"{('-' if pm is None else pm):>8} "
              f"{('Y' if rec.get('reset') else '-'):>4} {span}")

def verdict(rows, window=None):
    """给出四类实测结论，不做推断。"""
    out = []
    lost = [r for r in rows if (r.get("prevMissing") or 0) > 0]
    out.append(f"请求数 {len(rows)}；有元素消失的请求 {len(lost)} 个")
    if not rows:
        return out
    peak_tools = max(tool_items(r) for r in rows)
    last_tools = tool_items(rows[-1])
    out.append(f"工具项峰值 {peak_tools}，最后一次请求 {last_tools}")
    collapse = [r for r in lost if tool_items(r) == 0 and peak_tools > 0]
    if collapse:
        out.append(f"其中 {len(collapse)} 次是「工具项归零且元素变少」——突变候选："
                   + ", ".join(str(r.get("ts", ""))[11:19] for r in collapse))
    resets = [r for r in rows if r.get("reset")]
    if resets:
        out.append(f"换对话（首个问句变了）{len(resets)} 次："
                   + ", ".join(str(r.get("ts", ""))[11:19] for r in resets)
                   + "——这些时刻易失表整表作废")
    folds = [r for r in rows if r.get("replaced", 0) > 0]
    out.append(f"SimiGo 折叠（replaced>0）的请求 {len(folds)} 个，"
               f"合计换入 {sum(r.get('replaced', 0) for r in folds)} 个元素摘要")
    agent_only = [r for r in lost if r.get("replaced", 0) == 0]
    if agent_only:
        out.append(f"元素变少但 SimiGo 没有折叠的请求 {len(agent_only)} 个"
                   "——那是客户端自己在删，不是我们删的"
                   "（= agent 自己的压缩边界）")
    grow = [r for r in rows if (r.get("prevMissing") or 0) == 0
            and r.get("liveElements", 0) == 0]
    if grow:
        out.append(f"{len(grow)} 次请求没有任何可摘要元素（首轮或纯问句轮）")
    total_in = sum(r.get("chars", 0) for r in rows)
    out.append(f"这些请求的输入字符合计 {total_in:,}")
    peak = max((r.get("chars", 0) for r in rows), default=0)
    # 只报量级：字符→token 的比例取决于中英混排，别拿它当账。
    line = f"最大单请求 {peak:,} 字（≈{peak // 2:,} token，量级）"
    models = {r.get("model") for r in rows if r.get("model")}
    if not window:
        window = next((r.get("windowTokens") for r in rows if r.get("windowTokens")), None)
    if models:
        line += f"，模型 {'/'.join(sorted(models))}"
    if window:
        # 窗口是模型的事实，由调用方给（`curl /v1/models` 的 simigo.context_window），
        # 不在代码里写死 128K/256K——那是自设的门（owner 2026-12-03）。
        fill = peak / (window * 2.0) * 100
        line += f"，占窗口 {window:,} token 的 {fill:.2f}%"
    else:
        line += "，窗口未知（--window 传该模型真实上下文，别用固定 128K/256K 当门）"
    out.append(line)
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.environ.get("PROMPT_SHAPE_FILE", DEFAULT))
    ap.add_argument("--session", default=None, help="会话 id 前缀")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--window", type=int, default=None,
                    help="所选模型的真实上下文窗口（token），取自 /v1/models 的 "
                         "simigo.context_window；不传就只报字数")
    args = ap.parse_args()
    if not os.path.exists(args.file):
        print(f"没有探针文件：{args.file}", file=sys.stderr)
        return 1
    rows = load(args.file)
    if args.session:
        rows = [r for r in rows if str(r.get("session", "")).startswith(args.session)]
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, indent=1))
        return 0
    by_session = collections.OrderedDict()
    for r in rows:
        by_session.setdefault(str(r.get("session", "?")), []).append(r)
    print(f"文件 {args.file}：{len(rows)} 条请求，{len(by_session)} 个会话")
    for session, recs in by_session.items():
        print(f"\nsession={session}")
        timeline(recs)
        for line in verdict(recs, window=args.window):
            print(f"  · {line}")
        graph = edges(recs)
        if graph:
            print(f"  · 依赖边 {len(graph)} 条（调用 → 结果 → 下一个元素）")
            for e in graph:
                print(f"      {e['tool']}({e['args']}) → {e['result_chars']} 字"
                      f" {e['result_sha']} → {e['consumer']}")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
