# SimiGoBridge

A Swift replacement for the Python `codex-chatgpt-bridge`: a loopback MCP server
that lets a cloud ChatGPT session review local work and, when enabled, hand one
concrete task to the local Codex.

```
swift build -c release
.build/release/simigo-bridge                      # reads ~/.codex-chatgpt-bridge/config.toml
.build/release/simigo-bridge --config other.toml --port 8799
```

The existing TOML config keeps working; only `host`, `port`, `auth_token`,
`connector_secret`, `trust_mode`, `tool_profile`, `enable_codex_tasks`,
`max_file_chars`, `max_write_chars` and `[[grants]]` are read.

## What it exposes

| Profile | Tools |
|---|---|
| `delegate` | `bridge_status`, `codex_delegate` |
| `full` | the above plus `list_grants`, `search_files`, `read_file`, `write_file` |

`POST /mcp` takes `Authorization: Bearer <auth_token>`; `POST /mcp/<connector_secret>`
takes the secret in the path. `GET /healthz` answers without auth.

## Boundaries

- Binds `127.0.0.1` only; a non-loopback `host` is refused at startup.
- Every file path must resolve inside a grant with the matching access; symlink
  escapes and credential-shaped paths are refused.
- The bridge is a channel, not a conclusion. What a cloud session reads or says
  through it is advisory; nothing here writes the Information Space.
- `codex_delegate` needs an `execute` grant and a real directory as `cwd`.

## Not ported

Browser-profile login, connector registration UI, the persistent bridge session
store, and the `full`-profile `set_bridge_mode` / `grant_path` mutations. Those
are admin surfaces; this module is the review channel.
