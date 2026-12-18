---
name: dsh-all-update
description: One-command updater for DSH plugins/marketplace, MCP/CLI tools and installed skills. Cross-platform (Windows/macOS/Linux). Discovers skill upstreams dynamically. Use when the user says 一键更新 / 更新插件 / 更新技能 / 检查哪些能更新 / 升级 PPT MASTER / impeccable 等技能. Health check with -Check, query-only with -DryRun. Never restarts DSH.
---

# DSH Universal Updater

A single PowerShell 7 script that brings every part of a DSH installation up to date:

- **Plugins + marketplace** — reads the active profile's `package.json` dependencies, checks npm / GitHub releases, installs updates via pnpm.
- **MCP / CLI tools** — manifest-driven (`mcp-tools.json`); npm / config / binary strategies.
- **Skills** — dynamically scans the skills directory, resolves each skill's upstream from `skill-sources.json` or the skill's own metadata, and applies the right strategy (npm / GitHub release / GitHub subtree / commit / skip).
- **Verify** — re-reads installed version/commit after every update; never claims success unless re-read matches.

Designed for **Windows + macOS + Linux**. No OS-specific path is hardcoded in the script; everything is auto-detected or supplied via `config.json` with `${DSH_HOME}`, `${HOME}` placeholders.

## Files

| File | Purpose |
|---|---|
| `scripts/dsh-all-update.ps1` | The updater (PowerShell 7) |
| `scripts/config.example.json` | Copy to `config.json` for machine-specific paths / proxy / token |
| `scripts/skill-sources.json` | Skill upstream overrides (only needed for non-default strategies) |
| `scripts/mcp-tools.json` | MCP/CLI tool manifest (empty by default; add the tools you installed) |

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

# Override paths on a Mac
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ProfileDir ~/.dsh/profiles/desktop -SkillsRoot ~/.dsh/skills

# Keep backups/temp from this run (default: auto-cleaned after verification)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -KeepBackups
```

## Discovery model (the key design)

1. **Plugins**: every dependency in the active profile's `package.json` is a plugin. npm version or GitHub tarball tag is queried automatically.
2. **Skills**: every directory in the skills root is scanned. For each:
   - `skill-sources.json` entry → use its exact strategy;
   - otherwise, auto-detect a GitHub repo from `DSH-INSTALL.md`, `INSTALL-DSH.md`, or `SKILL.md` frontmatter (`source:`/`repo:`/`repository:`/`upstream:`);
   - no upstream metadata → skipped (built-in / local-only skill).
   New skills with metadata are picked up without editing this repo.
3. **MCP/CLI tools**: driven by `mcp-tools.json` — intentionally empty by default so the updater works anywhere; add entries for the tools you actually installed.

Strategies: `npm-skill`, `github-release`, `github-commit`, `github-subtree`, `skip` (localized/custom, never overwrite), `special` (self-managed).

## Hard rules

- **Never restart DSH.** Binary/plugin updates only land on disk; restart is the user's call.
- **Verify before claiming success.** After update, re-read version/commit; mismatch → `failed`.
- **Auto-cleanup.** Backups/temp from the current run are deleted after successful verification; `-KeepBackups` keeps them. Failed runs keep previous backups for diagnosis.
- **Token safety.** GitHub token is read from `$env:GH_TOKEN` or `githubTokenFile` (default `~/.dsh/secrets/github.token`); never printed or written into repo/config.
- **Proxy-aware.** Uses `HTTPS_PROXY`/`HTTP_PROXY` (default `http://127.0.0.1:7897`, configurable). `-NoProxy` disables. On macOS CI/local without Clash, set `noProxy: true` in `config.json`.
- **Cross-platform paths.** Script and manifests accept `${DSH_HOME}`, `${HOME}`, `${USERPROFILE}`, `${LOCALAPPDATA}`, `${PROGRAMFILES}` placeholders.

## Install on a new machine (e.g. Mac)

1. Clone this repo anywhere.
2. Copy `scripts/config.example.json` → `scripts/config.json`; set `githubTokenFile` to your token path and `profileDir` / `skillsRoot` if DSH home differs.
3. Add your MCP/CLI tools to `scripts/mcp-tools.json` (optional).
4. Run `pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check`; fix any `query-failed` paths.
5. Optionally install as a DSH skill: symlink/copy this folder into `~/.dsh/skills/dsh-all-update`.

## Exit codes

`0` all current / success · `1` update or verification failure · `2` check found outdated items.
