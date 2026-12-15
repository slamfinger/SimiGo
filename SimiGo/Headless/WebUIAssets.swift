import Foundation

/// The portable shell's operator page, as bytes rather than files.
///
/// Three reasons it is not a resource bundle:
/// - the same three strings compile into the macOS app, the SwiftPM target and
///   the Windows / Linux executable, so there is exactly one copy to keep true;
/// - there is no build step, no CDN and no external request, so `GET /ui` works
///   on a machine that has never been online;
/// - a test can compare the served bytes to the constant, which is the only way
///   to state "the page the operator got is the page in the repository".
///
/// It is deliberately read-only. Settings live in `config.json` (one authority),
/// and the host routes carry every mutation. A second settings surface is how
/// the two copies of a default start disagreeing.
enum WebUIAssets {
    /// The route prefix. Everything under it is loopback-plaintext only; see
    /// `HTTPServer.localbRoutePolicy`.
    static let routePrefix = "/ui"

    /// Exact-path table: an embedded asset has no directory of its own, so an
    /// unknown path is a 404 rather than a filesystem lookup.
    static func asset(forPath path: String) -> (contentType: String, body: String)? {
        switch path {
        case "/ui", "/ui/":
            return ("text/html; charset=utf-8", index)
        case "/ui/app.css":
            return ("text/css; charset=utf-8", stylesheet)
        case "/ui/app.js":
            return ("text/javascript; charset=utf-8", script)
        default:
            return nil
        }
    }

    /// `default-src 'none'` with the three things this page actually uses. No
    /// inline script or style, so no `'unsafe-inline'`: the assets are same-
    /// origin files and the policy says so.
    static let contentSecurityPolicy =
        "default-src 'none'; script-src 'self'; style-src 'self'; "
        + "connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'"

    static let index = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>SimiGo</title>
<link rel="stylesheet" href="/ui/app.css">
</head>
<body>
<header>
  <span id="mode" class="badge">…</span>
  <h1>SimiGo</h1>
  <span id="model" class="muted"></span>
</header>

<main>
  <section>
    <h2>宿主</h2>
    <dl id="host"><dt>读取中…</dt></dl>
  </section>

  <section>
    <h2>检索</h2>
    <form id="search">
      <input id="q" name="q" placeholder="关键词" autocomplete="off" autofocus>
      <button type="submit">检索</button>
    </form>
    <p id="search-note" class="muted"></p>
    <ol id="hits"></ol>
  </section>

  <section id="reader-section" hidden>
    <h2>对象 <span id="reader-id" class="muted"></span></h2>
    <pre id="reader"></pre>
  </section>
</main>

<footer>
  配置：<code id="config">…</code>
  <span class="muted">— 改完重启宿主生效；本页只读。</span>
</footer>

<script src="/ui/app.js"></script>
</body>
</html>
"""#

    static let stylesheet = #"""
:root {
  --fg: #1c1c1e;
  --muted: #6b6b70;
  --line: #d8d8dc;
  --bg: #fbfbfc;
  --accent: #14539a;
}
@media (prefers-color-scheme: dark) {
  :root {
    --fg: #ececef;
    --muted: #9a9aa2;
    --line: #3a3a3f;
    --bg: #17171a;
    --accent: #7cb2f0;
  }
}
* { box-sizing: border-box; }
body {
  margin: 0 auto;
  max-width: 46rem;
  padding: 1.5rem 1.25rem 3rem;
  font: 15px/1.55 -apple-system, "Segoe UI", system-ui, sans-serif;
  color: var(--fg);
  background: var(--bg);
}
header { display: flex; align-items: baseline; gap: .6rem; }
h1 { font-size: 1.15rem; margin: 0; letter-spacing: .02em; }
h2 { font-size: .82rem; text-transform: uppercase; letter-spacing: .08em;
     color: var(--muted); margin: 1.8rem 0 .6rem; font-weight: 600; }
.badge {
  font-size: .72rem; padding: .12rem .45rem; border-radius: .5rem;
  border: 1px solid var(--line); color: var(--muted);
}
.badge.live { color: var(--accent); border-color: var(--accent); }
.muted { color: var(--muted); }
dl { display: grid; grid-template-columns: 11rem 1fr; gap: .25rem .9rem; margin: 0; }
dt { color: var(--muted); }
dd { margin: 0; overflow-wrap: anywhere; }
form { display: flex; gap: .5rem; }
input, button {
  font: inherit; color: inherit; background: transparent;
  border: 1px solid var(--line); border-radius: .4rem; padding: .35rem .6rem;
}
input { flex: 1; }
button { cursor: pointer; }
button:hover { border-color: var(--accent); color: var(--accent); }
ol { padding-left: 1.2rem; }
li { margin: .5rem 0; }
li a { color: var(--accent); text-decoration: none; }
li a:hover { text-decoration: underline; }
li .kind {
  font-size: .72rem; color: var(--muted); border: 1px solid var(--line);
  border-radius: .35rem; padding: 0 .3rem; margin-right: .4rem;
}
li .locator { font-size: .76rem; color: var(--muted); display: block; }
pre {
  white-space: pre-wrap; overflow-wrap: anywhere; margin: 0;
  padding: .8rem; border: 1px solid var(--line); border-radius: .5rem;
  background: rgba(127,127,127,.06); max-height: 60vh; overflow: auto;
}
footer { margin-top: 2.5rem; font-size: .82rem; color: var(--muted); }
code { font-size: .82rem; }
.error { color: #b3261e; }
"""#

    static let script = #"""
"use strict";

const $ = (id) => document.getElementById(id);

async function getJSON(path) {
  const response = await fetch(path, { headers: { accept: "application/json" } });
  const text = await response.text();
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch (_) { body = null; }
  if (!response.ok) {
    const detail = body && (body.error || body.reason || body.detail);
    throw new Error((detail || ("HTTP " + response.status)) + "");
  }
  return body;
}

function row(list, name, value) {
  const dt = document.createElement("dt");
  dt.textContent = name;
  const dd = document.createElement("dd");
  dd.textContent = value === null || value === undefined || value === ""
    ? "—" : String(value);
  list.append(dt, dd);
}

async function loadHost() {
  const list = $("host");
  list.textContent = "";
  let env = null;
  let models = null;
  const [envResult, modelsResult] = await Promise.allSettled([
    getJSON("/v1/simigo/env"),
    getJSON("/v1/models"),
  ]);
  if (envResult.status === "fulfilled") env = envResult.value;
  if (modelsResult.status === "fulfilled") models = modelsResult.value;

  const ids = (models && models.data ? models.data : [])
    .map((entry) => entry && entry.id).filter(Boolean);
  const badge = $("mode");
  const onlyInformationSpace = ids.length === 1 && ids[0] === "local";
  badge.textContent = onlyInformationSpace ? "信息空间" : "模型";
  badge.className = "badge live";
  $("model").textContent = ids.length ? ids.join(" · ") : "（无模型）";

  if (envResult.status !== "fulfilled") {
    row(list, "宿主", "读取失败：" + envResult.reason.message);
    return;
  }
  const db = env.database || {};
  row(list, "托管根", env.managed_root);
  row(list, "数据库", db.path);
  row(list, "数据库可读", db.available ? "是" : (db.exists ? "否（存在但不可读）" : "否（尚未创建）"));
  row(list, "schema", db.schema_version);
  row(list, "本地引擎", env.llama_server);
  row(list, "LOCALB", env.localb);
  $("config").textContent = env.managed_root
    ? env.managed_root.replace(/[\/\\]$/, "") + "/config.json"
    : "…";
}

function renderHits(payload) {
  const list = $("hits");
  const note = $("search-note");
  list.textContent = "";
  const items = payload && Array.isArray(payload.items) ? payload.items : [];
  const brief = payload && typeof payload.brief === "string" ? payload.brief : "";
  const empty = payload && typeof payload.empty_reason === "string"
    ? payload.empty_reason : "";
  note.textContent = items.length
    ? items.length + " 条命中" + (brief ? "：" + brief : "")
    : (brief || (empty ? "没有命中（" + empty + "）" : "没有命中"));
  for (const item of items) {
    const li = document.createElement("li");
    const kind = document.createElement("span");
    kind.className = "kind";
    kind.textContent = item.kind || "?";
    const text = (item.text || item.item_id || "").slice(0, 160) || "（无文本）";
    // Only an `object:` item has a body at /is/object. A turn or a settlement
    // has no whole-text route (the contract says so), so it is shown as a
    // snippet and not offered as a link that would 404.
    const readable = typeof item.item_id === "string"
      && item.item_id.startsWith("object:");
    const head = document.createElement(readable ? "a" : "span");
    head.textContent = text;
    if (readable) {
      head.href = "#";
      head.addEventListener("click", (event) => {
        event.preventDefault();
        readObject(item.item_id);
      });
    }
    const locator = document.createElement("span");
    locator.className = "locator";
    locator.textContent = (item.locator || "")
      + (readable ? "" : " · 无对象全文");
    li.append(kind, head, locator);
    list.append(li);
  }
}

async function readObject(id) {
  const section = $("reader-section");
  section.hidden = false;
  $("reader-id").textContent = id;
  $("reader").textContent = "读取中…";
  try {
    const body = await getJSON("/v1/simigo/is/object?id=" + encodeURIComponent(id));
    const text = typeof body.payload === "string"
      ? body.payload
      : JSON.stringify(body, null, 2);
    $("reader").textContent = text;
    $("reader").className = "";
  } catch (error) {
    $("reader").textContent = error.message;
    $("reader").className = "error";
  }
}

$("search").addEventListener("submit", async (event) => {
  event.preventDefault();
  const query = $("q").value.trim();
  if (!query) return;
  const note = $("search-note");
  note.textContent = "检索中…";
  try {
    const payload = await getJSON(
      "/v1/simigo/search?query=" + encodeURIComponent(query) + "&limit=20");
    renderHits(payload);
  } catch (error) {
    $("hits").textContent = "";
    note.textContent = error.message;
  }
});

loadHost();
"""#
}
