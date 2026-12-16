#!/usr/bin/env python3
"""Project GET /v1/models into codex's model_catalog_json.

The catalog is a list of *ids*, never labels: codex writes the chosen slug
straight into config.toml's `model`, and VeriCarry refuses anything absent from
GET /v1/models. A hand-written entry whose slug was a group heading
("Local models") therefore became a permanent 400 on every turn.

Local weights are not enumerated: one `local` alias resolves to whatever the
serving engine has loaded, and switching is a settings-panel act, so clients
carry no per-model list.

Hand-curated entries (web-login models that VeriCarry does not serve) survive:
only slugs listed in the top-level `_vericarry_managed_slugs` marker are replaced.
"""
import json
import os
import sys
import urllib.request

BASE = os.environ.get("VERICARRY_BASE_URL", "http://127.0.0.1:8000")
CATALOG = os.path.expanduser(os.environ.get("CODEX_MODELS_JSON", "~/.codex/models.json"))
# Media models are served but cannot answer a codex turn; listing them would
# only turn a picker mistake into a runtime failure.
MEDIA_PREFIXES = ("qwen-image", "wan", "qwen-audio")


def template(slug, display, description, priority, context, tools, vision):
    return {
        "slug": slug,
        "display_name": display,
        "description": description,
        "default_reasoning_level": "high",
        "supported_reasoning_levels": [
            {"effort": "low", "description": "Light reasoning"},
            {"effort": "high", "description": "Enhanced reasoning"},
            {"effort": "max", "description": "Deep reasoning"},
        ],
        "shell_type": "shell_command",
        "visibility": "list",
        "supported_in_api": True,
        "priority": priority,
        "base_instructions": "",
        "supports_reasoning_summaries": True,
        "default_reasoning_summary": "none",
        "support_verbosity": False,
        "apply_patch_tool_type": "freeform",
        "truncation_policy": {"mode": "bytes", "limit": 10000},
        "context_window": context,
        "max_context_window": context,
        "effective_context_window_percent": 95,
        "supports_parallel_tool_calls": tools,
        "experimental_supported_tools": [],
        "input_modalities": ["text", "image"] if vision else ["text"],
    }


def fetch():
    with urllib.request.urlopen(BASE + "/v1/models", timeout=8) as r:
        return json.load(r)["data"]


def ours(m):
    """Entries written by an older hand-maintained block: no marker existed then,
    so the first run of this tool must still recognise them and drop them."""
    slug = m.get("slug", "")
    desc = m.get("description", "")
    name = m.get("display_name", "")
    return (slug == "Local models" or name.startswith("VeriCarry · ")
            or desc.startswith("VeriCarry 转发 · ") or desc.startswith("Local VeriCarry "))


def build(entries):
    out, prio = [], 30
    for m in entries:
        mid = m.get("id", "")
        if not mid or mid.startswith("vericarry-information-space"):
            continue
        if mid == "local":
            ctx = 262144
            serving = m.get("serves")
            for other in entries:
                if other.get("id") == serving:
                    ctx = other.get("effectiveContextLength") or other.get("contextLength") or ctx
            out.append(template("local", "本地 · 当前加载（local）",
                                "VeriCarry 本机引擎；换模型在设置面板，客户端不跟踪名称",
                                prio, ctx, True, False))
            continue
        if "/" in mid:
            continue  # local weights stay behind the `local` alias
        if any(mid.startswith(p) for p in MEDIA_PREFIXES):
            continue
        out.append(template(mid, "VeriCarry · " + mid, "VeriCarry 转发 · " + mid,
                            prio, 262144, True, False))
        prio += 1
    return out


def main():
    entries = fetch()
    doc = {"models": []}
    if os.path.exists(CATALOG):
        with open(CATALOG) as f:
            doc = json.load(f)
    # The marker key is read in BOTH spellings: the file in the wild carries
    # the CamelCase form, this tool writes the lower-case one. Reading only one
    # of them silently disables the pruning of previously managed slugs, and a
    # stale entry is a permanent 400 on every turn once the model is gone.
    managed = set(doc.get("_vericarry_managed_slugs", []))
    managed |= set(doc.get("_VeriCarry_managed_slugs", []))
    kept = [m for m in doc.get("models", [])
            if m.get("slug") not in managed and not ours(m)]
    fresh = build(entries)
    doc["models"] = kept + fresh
    doc["_vericarry_managed_slugs"] = [m["slug"] for m in fresh]
    doc.pop("_VeriCarry_managed_slugs", None)
    with open(CATALOG, "w") as f:
        json.dump(doc, f, ensure_ascii=False, indent=1)
    print("kept %d hand-curated, wrote %d from /v1/models -> %s"
          % (len(kept), len(fresh), CATALOG))
    for m in fresh:
        print("  %-28s %s" % (m["slug"], m["display_name"]))


if __name__ == "__main__":
    sys.exit(main())
