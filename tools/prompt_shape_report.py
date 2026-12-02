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
               if it.get("kind") in TOOL_KINDS or it.get("role") == "tool")

def timeline(rows):
    print(f"  {'#':>3} {'time':8} {'msgs':>5} {'user':>4} {'asst':>4} {'tool':>4} "
          f"{'chars':>9} {'live':>5} {'repl':>5} {'drop':>5} {'prevMiss':>8} window")
    for i, rec in enumerate(rows, 1):
        roles = rec.get("roles", {})
        ts = rec.get("ts", "")
        clock = ts[11:19] if len(ts) >= 19 else ts
        w = "-"
        if rec.get("windowStart") is not None:
            w = f"{rec['windowStart']}..{rec['windowEnd']}"
        pm = rec.get("prevMissing")
        print(f"  {i:>3} {clock:8} {rec.get('messages',0):>5} "
              f"{roles.get('user',0):>4} {roles.get('assistant',0):>4} {tool_items(rec):>4} "
              f"{rec.get('chars',0):>9} {rec.get('liveElements',0):>5} "
              f"{rec.get('replaced',0):>5} {rec.get('dropped',0):>5} "
              f"{('-' if pm is None else pm):>8} {w}")

def verdict(rows):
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
    grow = [r for r in rows if (r.get("prevMissing") or 0) == 0
            and r.get("liveElements", 0) == 0]
    if grow:
        out.append(f"{len(grow)} 次请求没有任何可摘要元素（首轮或纯问句轮）")
    total_in = sum(r.get("chars", 0) for r in rows)
    out.append(f"这些请求的输入字符合计 {total_in:,}")
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.environ.get("PROMPT_SHAPE_FILE", DEFAULT))
    ap.add_argument("--session", default=None, help="会话 id 前缀")
    ap.add_argument("--json", action="store_true")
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
        for line in verdict(recs):
            print(f"  · {line}")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
