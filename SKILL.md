---
name: dsh-all-update
description: One-command updater for DSH plugins/marketplace, MCP/CLI tools and installed skills. Cross-platform (Windows/macOS/Linux). Discovers skill upstreams dynamically. Use when the user says 一键更新 / 更新插件 / 更新技能 / 检查哪些能更新 / 升级 PPT MASTER / impeccable 等技能. Health check with -Check, query-only with -DryRun. Never restarts DSH.
---

# DSH Universal Updater

A PowerShell 7 script plus a macOS/Linux bash port that bring every part of a DSH installation up to date:

- **Plugins + marketplace** — reads the active profile's `package.json` (dependencies/optional/dev), checks npm / GitHub releases, installs via pnpm.
- **MCP / CLI tools** — manifest-driven (`mcp-tools.json`, empty in the repo); copy an example to gitignored `mcp-tools.local.json` for your machine, or pass `-ToolsFile` / `--tools-file`. npm / config / binary strategies.
- **Skills** — dynamically scans the skills directory, resolves each skill's upstream from `skill-sources.json` or the skill's own metadata, and applies the right strategy (npm / GitHub release / GitHub subtree / commit / skip). Non-standard layouts need a `subtree` hint in `skill-sources.json`.
- **Verify** — re-reads installed version/commit after every update; never claims success unless re-read matches.

Runs on **Windows / macOS / Linux** (PowerShell 7) and **macOS / Linux** (bash port). No Windows-only commands. No DSH restart.

## Files

| File | Purpose |
|---|---|
| `scripts/dsh-all-update.ps1` | The updater (PowerShell 7) |
| `scripts/dsh-all-update.sh` | macOS/Linux bash port (also exposes `discover`) |
| `scripts/dsh-discover.mjs` | Discovery helper: skill upstreams, new skills, new plugins |
| `scripts/config.example.json` | Copy to `config.json` for machine-specific paths / proxy / token (gitignored) |
| `scripts/skill-sources.json` | Skill upstream overrides (only needed for non-default strategies) |
| `scripts/mcp-tools.json` | Empty tracked manifest (safe on any machine); resolver: `-ToolsFile` > `mcp-tools.local.json` > this file |
| `scripts/mcp-tools.example.windows.json` | Windows example (moli binary + agent-desktop/rea-agents/modern-web-guidance npm) |
| `scripts/mcp-tools.example.mac.json` | macOS example (moli binary + rea-agents npm) |
| `scripts/mcp-tools.local.json` | Machine-local manifest (gitignored); copy an example and edit paths |
| `scripts/dsh-compatibility-doctor.ps1` | Diagnose/repair/verify DSH plugin compatibility red tags (installed-manifest gate + discovery cache) |
| `scripts/dsh-compatibility-doctor.README.md` | Red-tag data sources and doctor usage |

## Usage

```powershell
# Health check (table + exit 2 if anything is outdated)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check

# Query only, no install
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -DryRun

# Full update + verify
pwsh -NoProfile -File scripts/dsh-all-update.ps1

# One section / one item
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Scope plugins
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Only ppt-master

# Override paths on any OS
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ProfileDir ~/.dsh/profiles/desktop -SkillsRoot ~/.dsh/skills

# Use a custom MCP/CLI tool manifest (otherwise mcp-tools.local.json is auto-detected)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ToolsFile ./my-tools.json

# Keep backups/temp from this run (default: temp auto-cleaned; backups kept on failure)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -KeepBackups
```

macOS/Linux bash port (no PowerShell required):

```bash
./scripts/dsh-all-update.sh --check
./scripts/dsh-all-update.sh --dry-run
./scripts/dsh-all-update.sh                    # full update + verify
./scripts/dsh-all-update.sh --scope plugins     # plugins | mcp | skill | all
./scripts/dsh-all-update.sh --only immaculate   # substring match
./scripts/dsh-all-update.sh --keep-backups
./scripts/dsh-all-update.sh --tools-file ./my-tools.json
```

Discovery (bash port on macOS/Linux; any OS can call the Node helper directly):

```bash
# Probe local skills that have no upstream mapping (skills.sh exact-name lookup)
./scripts/dsh-all-update.sh discover upstream [--limit 25] [--skill NAME]

# Fallback to GitHub code search for copies/forks (authenticated, rate-limited)
./scripts/dsh-all-update.sh discover upstream --deep --deep-limit 5

# Write high-confidence mappings to scripts/config.json (backs up config first)
./scripts/dsh-all-update.sh discover upstream --apply

# Discover new installable skills / plugins from public registries
./scripts/dsh-all-update.sh discover skills --query react --limit 10
./scripts/dsh-all-update.sh discover plugins --query memory --category memory --limit 10 [--refresh]

# Equivalent without the bash wrapper:
node scripts/dsh-discover.mjs --help
```

## Discovery model (the key design)

1. **Plugins**: every dependency in the active profile's `package.json` (dependencies + optionalDependencies + devDependencies) is a candidate. Local `file:`/`link:`/`workspace:`/alias specs are skipped as custom. npm version or GitHub tarball tag is queried automatically.
2. **Skills**: every directory in the skills root is scanned. For each:
   - `skill-sources.json` entry → use its exact strategy;
   - otherwise, auto-detect a GitHub repo from `DSH-INSTALL.md`, `INSTALL-DSH.md`, or `SKILL.md` frontmatter (`source:`/`repo:`/`repository:`/`upstream:`/`commit:`);
   - auto-detected repos probe common subtrees (`skills/<name>`, `.claude/skills/<name>`) after clone; if none matches, the item is reported as `manual` — add a `subtree` entry to `skill-sources.json`.
   - no upstream metadata → skipped (built-in / local-only skill).
3. **Discovery helper (`dsh-discover.mjs`)**: `upstream` probes skills without a mapping via the skills.sh search API (exact name match), resolves the GitHub subtree and compares SKILL.md content (5-gram + line Jaccard) before reporting high/medium/name-only confidence; `--deep` adds GitHub code search, `--apply` only writes high-confidence mappings with a resolved subtree. `skills` lists new skills from skills.sh, and `plugins` lists uninstalled plugins from the public `dsh-plugin-catalog` index (24h cache, filtered against installed deps/repos).
4. **MCP/CLI tools**: driven by the tool manifest (`kind`: `npm` / `config` / `binary`). Resolution order: `-ToolsFile`/`--tools-file`, then gitignored `mcp-tools.local.json`, then the empty tracked `mcp-tools.json`. Copy `mcp-tools.example.windows.json` or `mcp-tools.example.mac.json` to `mcp-tools.local.json` and adjust paths. An empty manifest prints a clear hint at runtime.

Strategies: `npm-skill`, `github-release`, `github-commit`, `github-subtree`, `skip` (localized/custom, never overwrite), `special` (self-managed).

**Pinning a skill**: for `github-commit` / `github-subtree`, add a `pin` field (short or full commit SHA) to the source entry, e.g. `"pin":"326dadc"`. The updater uses the pinned commit as target without calling the remote for the latest HEAD and skips auto-chasing; an update (if local differs) checks out that exact commit. It also reports when the upstream has moved past the pinned commit (informational, no auto-update). Remove `pin` to resume upstream tracking. `reverse-engineer-anything` is currently pinned to `326dadc`.

## Hard rules

- **Never restart DSH.** Updates only land on disk; restart is the user's decision.
- **Verify before claiming success.** After update, re-read version/commit; mismatch → `failed`.
- **Smoke-test every MCP after an update (mandatory).** Re-reading a version is not verification. After any update, actually call each MCP server once and confirm a normal response before reporting completion: `mcp__agent-desktop__desktop_version` (agent-desktop), a `firecrawl_search`/`firecrawl_credit_usage` (firecrawl), a `mcp__rea__rea_tools` (REA), and a `web_fetch`/Moli fetch (web provider). Report any endpoint that fails; do not claim all green until each has been exercised.
- **Cleanup.** Temp files from the current run are auto-deleted after verification; `-KeepBackups` keeps them. Skill backups are kept on failure and cleaned only on success. Failed runs never lose this run's backup.
- **Token safety.** GitHub token is read from `$env:GH_TOKEN` or `githubTokenFile` (default `~/.dsh/secrets/github.token`); never printed, never embedded into clone URLs (uses git extraheader).
- **Proxy-aware.** Only sets `HTTPS_PROXY`/`HTTP_PROXY` when you explicitly configure `proxy`, or preserves your system env; `-NoProxy` clears them. Default: no proxy is set.
- **Cross-platform paths.** Script and manifests accept `${DSH_HOME}`, `${HOME}`, `${USERPROFILE}`, `${LOCALAPPDATA}`, `${PROGRAMFILES}` placeholders. `dshExe` is only a real DSH/Electron executable for RunAsNode; a pnpm shim is never treated as Electron.

## Install on a new machine (e.g. Mac)

1. Install git, node/npm and jq/curl (`brew install git node jq`). PowerShell 7 is optional: install `brew install --cask powershell` for the PS1 path; otherwise use the bash port.
2. Clone this repo.
3. `cp scripts/config.example.json scripts/config.json`; set `githubTokenFile` to your token path and `profileDir` / `skillsRoot` if DSH home differs (default `~/.dsh`).
4. Optionally `mkdir -p ~/.dsh/secrets && printf '%s' 'TOKEN' > ~/.dsh/secrets/github.token && chmod 600 ~/.dsh/secrets/github.token`.
5. Run `pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check` (or `./scripts/dsh-all-update.sh --check` without PowerShell); fix any `query-failed` paths.
6. Optionally install as a DSH skill: symlink/copy this folder into `~/.dsh/skills/dsh-all-update`.

## Exit codes

`0` all current / success · `1` update or verification failure · `2` check found outdated items.
