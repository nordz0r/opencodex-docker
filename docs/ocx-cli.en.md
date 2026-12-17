<p align="right"><b>English</b> · <a href="ocx-cli.md">Русский</a></p>

# ocx CLI — connect Codex CLI, Claude Code, Claude Desktop, Grok Build and Oh My Pi to an OpenCodex hub

[`bin/ocx.mjs`](../bin/ocx.mjs) configures AI coding clients on your workstation to use a running
OpenCodex hub (for example the [opencodex-docker](../README.en.md) container). When the installed `ocx` is connected, it owns synchronization.
In standalone mode the script downloads the catalog using your key and journals the original files.

- Single file, no dependencies, no build step. Needs **Node.js ≥ 18** (built-in `fetch`).
- Linux, macOS, Windows and WSL (on WSL it also updates the Windows-side client homes it finds).
- No local OpenCodex install, proxy or service is required on the workstation.

## Install

```bash
curl -fsSLo ocx.mjs https://raw.githubusercontent.com/nordz0r/opencodex-docker/main/bin/ocx.mjs
node ocx.mjs --help
```

Or from a clone: `node bin/ocx.mjs --help`. On Unix you can also `chmod +x ocx.mjs && ./ocx.mjs`.

## When ocx is connected

```bash
node ocx.mjs status
node ocx.mjs sync --dry-run
node ocx.mjs sync
```

Run `node ocx.mjs` in a terminal. The script checks `ocx connect status --json` and shows
the hub, the last catalog update and available actions. Use ↑↓ to select an action,
**Enter** to run it and **Esc** to cancel. A bare invocation without a terminal shows status.

- **Codex and Claude Code** refresh together via `ocx sync` when included in the connection.
- **Oh My Pi** with independent providers runs `omp models refresh --json` to update only the
  catalog. The report shows chat model counts before and after, with changes by provider.
  YAML files, keys and roles stay intact. Run `node ocx.mjs apply --client omp` for OMP alone.
- **Refresh both catalogs** runs `ocx sync` first and refreshes OMP afterwards.
  When OMP belongs to the hub connection, the shared `ocx sync` handles it.

`sync --dry-run` shows the scope and skips the sync. The native `ocx sync` determines the
actual changes. Afterwards the script compares the listed files it can read, reports model
changes and names known Codex and Claude Code settings that changed. The report covers
only those paths. The script flags a cached catalog when ocx reports the hub was unavailable.

- For connected clients, `apply` invokes `ocx sync` for the **whole connection**. When selecting a subset without
  a TTY, use `sync` or accept that scope with `apply -y`. This never forces native conflicts.
- The script pins the connection via `--expect-hub-key` or `--expect-link`. An unsupported
  CLI, a conflicting `--hub` or `OCX_HUB`, an unknown hub client or an ambiguous
  status stops the command. Errors never trigger direct writes as a fallback.
- `restore` uses the standalone journal and protects connected clients. `configure` and
  `models` still use the script's separate settings.

## Standalone mode

When ocx is absent or reports `disconnected`, use a key and choose individual clients.
`apply --dry-run` and `restore --dry-run` preview changes without writing files or the journal.
In a terminal the script asks for confirmation before writing.

## Point it at your hub

You need two things: the hub URL and the data-plane key (the contents of `secrets/ocx_api_token`
on the hub host — **not** a provider key).

```bash
node ocx.mjs configure --hub https://ocx.example.com  # hidden key input in a terminal
# Without a TTY: node ocx.mjs configure --hub https://ocx.example.com --token-stdin < /path/to/key
```

Hub URL is taken from, in order: `--hub <url>`, `OCX_HUB`, `"hub"` in
`$OCX_STATE_HOME/connection.json`, then `https://ocx.goldfinches.ru`.
Remote hubs must be **HTTPS**; plain HTTP is accepted only for `localhost`,
`127.0.0.1` and `[::1]`. No HTTPS yet? Use an SSH tunnel and the loopback URL:

```bash
ssh -N -L 10100:127.0.0.1:10100 user@hub-host &
export OCX_HUB=http://127.0.0.1:10100
```

Key precedence: `OCX_API_TOKEN`, an explicit `OCX_API_TOKEN_FILE`, `$OCX_STATE_HOME/api-key`,
then `~/.opencodex/service-api-token` (also the Windows profile on WSL).
A missing, unreadable or empty explicit key file aborts without falling back to another key.
`configure` saves the key only in its own `api-key` with mode `0600`; it does not change client files.

## Standalone commands

| Command | What it does |
|---|---|
| `node ocx.mjs` | In a terminal: interactive picker (space to toggle, `a` all, arrows/mouse, enter). Without a TTY: same as `status`. |
| `node ocx.mjs status [--client <id> ...]` | Read-only: hub URL, which clients are installed, which are managed by ocx, which files exist. |
| `node ocx.mjs configure [--hub <url>] [--omp-api <api>] [--token-stdin]` | Saves connection and OMP API; hidden key input in a TTY, explicit stdin input otherwise. |
| `node ocx.mjs models` | Lists the hub catalog (`GET /v1/catalog`): id, context window, kind (native / routed / combo), name. |
| `node ocx.mjs apply --client <id> [...] [-y] [--dry-run]` | Fetches the catalog and writes hub settings into the chosen clients. `-y` / `--yes` confirms overwriting manual edits without a TTY; the preview is still printed. |
| `node ocx.mjs restore --client <id> [...] [--dry-run]` | Restores the files saved before the first `apply` for those clients. |
| `node ocx.mjs help` / `--help` / `-h` | Usage. |

Client ids: `codex`, `claude` (alias `claude-code`), `claude-desktop`, `grok`, `omp`.
Global option: `--hub <url>`. `--omp-api` and `--token-stdin` are configure-only options.

## What `apply` changes

| Client | Files (default locations) | Notes |
|---|---|---|
| `codex` | `~/.codex/config.toml`, `~/.codex/opencodex-catalog.json` | Sets `model_provider = "opencodex"`, `[model_providers.opencodex]` with `base_url = <hub>/v1`, `wire_api = "responses"`, `requires_openai_auth = false`, `env_key = "OCX_API_TOKEN"`, and the model catalog. The key is not written; export `OCX_API_TOKEN` in the environment that launches Codex. |
| `claude` | `~/.claude/settings.json`, `~/.claude/cache/gateway-models.json` | `env.ANTHROPIC_BASE_URL`, `env.ANTHROPIC_AUTH_TOKEN`, gateway model discovery, opus/sonnet/fable/haiku slots and the `/model` picker from the hub assignments; sets `disableClaudeAiConnectors`. |
| `claude-desktop` | `Claude-3p/configLibrary/<id>.json` and `_meta.json` (`%LOCALAPPDATA%` on Windows, `~/.config` elsewhere) | Creates/updates and selects a gateway profile named `opencodex`. Refuses to switch away from a foreign profile that is currently selected. |
| `grok` | `~/.grok/config.toml` | Replaces a fenced `# >>> opencodex managed block` with the hub provider and one `ocx-<model>` entry per catalog model (Claude models excluded). |
| `omp` | `~/.omp/agent/models.yml`, existing `~/.omp/agent/config.yml` | Adds provider `ocx` with base models from `/v1/models`, enriched by `/v1/catalog`. API defaults to `openai-responses`, optionally `anthropic-messages`. Extends an existing `enabledProviders` list; preserves model roles including judge. |

Safety rules:

- The key is stored in plaintext in the Claude, Claude Desktop, Grok and Oh My Pi configs. All
  files are written with mode `0600`, atomically.
- Before writing, the original of each file is saved in the journal `~/.ocx-export/integrations.json`.
- `restore` refuses to overwrite a file edited after `apply` ("File changed since apply").
- `apply` shows manual changes against the journal and asks for confirmation in a TTY;
  without an interactive terminal, it refuses to overwrite them unless `apply -y`/`--yes`
  is passed. `-y`/`--yes` bypasses only this confirmation and does not bypass restore safeguards.
- The `models.yml` preview compares model IDs under `providers.ocx`. It lists all additions and
  removals and shows changed fields for matching IDs. A manual edit marker identifies values
  that differ from the last recorded write and will be overwritten. Check any roles that
  reference a removed model before confirming.
- Other settings use a `Δ | Key | Was | Now` table. API keys are masked.
  In a terminal Enter applies the changes and Esc cancels.
- A run holds the lock directory `~/.ocx-export/mutation.lock`; a second run fails instead of racing.
- An empty or invalid hub catalog aborts the run before anything is written.
- The log `~/.ocx-export/ocx-export.log` redacts tokens and keys.

## OMP API and model roles

`--omp-api` applies to standalone YAML configuration of the `ocx` provider.
An installed OMP with its own providers and no `providers.ocx` block in `models.yml`
only refreshes models. Preview the action with `node ocx.mjs apply --client omp --dry-run`.

```bash
node ocx.mjs configure --omp-api anthropic-messages
node ocx.mjs apply --client omp
node ocx.mjs configure --omp-api openai-responses
```

`configure` without `--omp-api` preserves the saved API. Claude aliases and pinned effort/fast
variants are excluded from OMP; reasoning capabilities come from the hub.

This version removes `--omp-judge` and `OCX_OMP_JUDGE`. Configure `modelRoles.judge` in omp
itself; `apply` preserves it along with the other model roles.


## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `OCX_HUB` | `https://ocx.goldfinches.ru` without a saved connection | hub origin |
| `OCX_API_TOKEN` | — | data-plane key (prefer a file) |
| `OCX_API_TOKEN_FILE` | — | explicit key file; read failures forbid fallback |
| `OCX_STATE_HOME` | `~/.ocx-export` | journal, lock, optional `connection.json` |
| `OCX_LOG_FILE` | `$OCX_STATE_HOME/ocx-export.log` | log file |
| `OCX_NONINTERACTIVE=1` | — | never open the picker (CI, scripts) |
| `OCX_ASSUME_TTY=1` | — | force the picker |
| `NO_COLOR` | — | disable colors |
| `CODEX_HOME`, `CLAUDE_CONFIG_DIR`, `GROK_HOME` | `~/.codex`, `~/.claude`, `~/.grok` | client homes |
| `PI_CONFIG_DIR` | `~/.omp` | omp config root; joined under `$HOME` like omp itself does (`PI_CONFIG_DIR=/x` → `$HOME/x/agent`) |
| `OPENCODEX_CLAUDE_DESKTOP_CONFIG_DIR`, `CLAUDE_USER_DATA_DIR` | see table above | Claude Desktop profile location |

## Examples

```bash
# What would be affected?
node ocx.mjs status

# Codex + Claude Code against a remote hub
OCX_HUB=https://ocx.example.com node ocx.mjs apply --client codex --client claude
export OCX_API_TOKEN="$(cat ~/.ocx-export/api-key)"   # for Codex
codex

# Refresh after models changed on the hub: just apply again
node ocx.mjs apply --client claude

# Script / CI: explicitly accept the previewed changes without a TTY
node ocx.mjs apply --client omp --yes

# Undo
node ocx.mjs restore --client codex --client claude

# On the hub host itself (container published on 127.0.0.1:10100)
OCX_HUB=http://127.0.0.1:10100 OCX_API_TOKEN_FILE=./secrets/ocx_api_token node bin/ocx.mjs models
```

## Troubleshooting

| Message | Meaning / fix |
|---|---|
| `No hub API key found` | Run `configure` with hidden key input or set `OCX_API_TOKEN_FILE`. |
| `Use HTTPS for a remote hub` | Use an HTTPS origin or an SSH tunnel to `http://127.0.0.1:10100`. |
| `Hub /v1/catalog: HTTP 401/403` | Wrong key, or hub behind a frontend with loopback bind (see main README). |
| `Hub catalog is empty` | No providers configured on the hub yet. |
| `Another mutation or interrupted run holds …/mutation.lock` | Make sure no other ocx run is active, then remove the directory. |
| `File changed since apply; refusing to overwrite` | `restore` protects manual edits. For a repeated `apply`, use `-y`/`--yes` in a noninteractive context, or review and confirm the changes in a TTY; restore remains strict. |
| `Claude Desktop currently selects a foreign profile` | Select the `opencodex` profile (or none) in Claude Desktop first. |

The interactive picker's labels are currently in Russian; all non-interactive commands print English.
