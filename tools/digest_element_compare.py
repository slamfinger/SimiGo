#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""两种 digest 渲染形状的对照读数（只读，不写库，不改生产代码）。

问题：把已结算的历史换成 digest，数组结构该不该变？

  A 删段插消息（现在的实现，renderedWithSpanTrace）
      被覆盖的轮整段删掉，在 head 处插入若干 role=user 的
      "[Earlier turn tN digest]"。条数减少、角色改变。
  B 就地换内容（候选）
      条数、角色、位置、tool_calls 全部不变，只把被覆盖元素的
      content 换成本元素的 digest。

量的是**对齐**，不是省字数：客户端下一轮发来的是原数组，服务端要能
逐元素对上。A 每删一段就把后面所有元素的位置挪一次；B 一位都不挪。

用法:
    python3 tools/digest_element_compare.py --dump ~/.simigo/logs/prompt_dump_d4020b.json
    python3 tools/digest_element_compare.py --dump A.json --dump B.json   # 连续两轮
仅依赖标准库。
"""
import argparse
import hashlib
import json
import sys

DIGEST_CHARS = 150  # 实测 digest 长度中位数附近（14–150）


def text_of(m):
    c = m.get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return "".join((b.get("text") or "") for b in c
                       if isinstance(b, dict))
    return ""


def classify(ms):
    """轮界 = user 消息；轮内元素 = assistant / tool。"""
    turn, out = -1, []
    for i, m in enumerate(ms):
        r = m.get("role")
        if r == "user":
            turn += 1
        kind = r
        if r == "assistant":
            kind = "leg" if (m.get("tool_calls") or []) else "answer"
        out.append((i, turn, kind, len(text_of(m))))
    return out


def segments(rows, n):
    seg = {}
    for i, t, kind, L in rows:
        if t >= 0:
            seg.setdefault(t, []).append(i)
    heads = {t: v[0] for t, v in seg.items()}
    return seg, heads


def render_a(ms, rows, covered):
    """删段插消息：每个被覆盖轮 -> 1 条 user digest 消息。"""
    seg, _ = segments(rows, len(ms))
    head = seg[0][0]
    drop, chain = set(), 0
    for t in range(covered):
        if t not in seg:
            continue
        drop.update(seg[t])
        chain += 1
    out = [ms[i] for i in range(len(ms)) if i not in drop]
    return out, head, chain


def render_b(ms, rows, covered, digest_chars):
    """就地换内容：结构不动，只换被覆盖元素的 content。"""
    out, changed = [], 0
    for i, t, kind, L in rows:
        m = dict(ms[i])
        if t < covered and kind in ("leg", "tool", "answer") and L > digest_chars:
            # digest 本体长度按 digest_chars 计（实测 14–150 字）
            m["content"] = "d" * digest_chars
            changed += 1
        out.append(m)
    return out, changed


def chars(ms):
    return sum(len(text_of(m)) for m in ms)


def prefix_identity(a, b):
    """逐元素比：同角色、同正文，最长一致前缀个数 + 首分叉位置。"""
    n = 0
    for x, y in zip(a, b):
        if x.get("role") != y.get("role"):
            break
        if text_of(x) != text_of(y):
            break
        n += 1
    return n


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dump", action="append", required=True)
    ap.add_argument("--covered", type=int, default=0,
                    help="被覆盖的轮数（默认：除最后一轮以外全部）")
    ap.add_argument("--digest-chars", type=int, default=DIGEST_CHARS)
    a = ap.parse_args()

    arrays = []
    for p in a.dump:
        d = json.load(open(p))
        arrays.append((p, d["messages"]))

    for p, ms in arrays:
        rows = classify(ms)
        seg, _ = segments(rows, len(ms))
        covered = a.covered or max(0, len(seg) - 1)
        cur = max(seg) if seg else -1

        outA, headA, chain = render_a(ms, rows, covered)
        outB, changed = render_b(ms, rows, covered, a.digest_chars)

        shift = len(ms) - len(outA)
        print(f"== {p}")
        print(f"   元素 {len(ms)} 条 / 轮 {len(seg)} 个 / 覆盖 {covered} 轮 / 当前轮 "
              f"t{cur} 起于 index {seg[cur][0] if cur >= 0 else '-'}")
        print(f"   A 删段插消息 : {len(ms)} -> {len(outA)} 条（链 {chain} 条），"
              f"当前问句 index {seg[cur][0]} -> {seg[cur][0] - shift}")
        print(f"   B 就地换内容 : {len(ms)} -> {len(outB)} 条（换 {changed} 个元素），"
              f"当前问句 index {seg[cur][0]} -> {seg[cur][0]}")
        print(f"   与原文逐元素一致前缀: A={prefix_identity(ms, outA)}  "
              f"B={prefix_identity(ms, outB)}  (共 {len(ms)} 条)")
        c0, cA, cB = chars(ms), chars(outA), chars(outB)
        print(f"   字符: 原 {c0} | A {cA} (省 {c0 - cA}, {(c0 - cA) / max(1, c0):.1%})"
              f" | B {cB} (省 {c0 - cB}, {(c0 - cB) / max(1, c0):.1%})")
        print(f"   每轮段内条数: " + " ".join(
            f"t{t}={len(v)}" for t, v in sorted(seg.items())))
    return 0


if __name__ == "__main__":
    sys.exit(main())
