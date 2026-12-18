---
name: dsh-all-update
description: One-command updater for DSH plugins/marketplace, MCP/CLI tools and installed skills. Cross-platform (Windows/macOS/Linux). Discovers skill upstreams dynamically. Use when the user says 一键更新 / 更新插件 / 更新技能 / 检查哪些能更新 / 升级 PPT MASTER / impeccable 等技能. Health check with -Check, query-only with -DryRun. Never restarts DSH.
---

# DSH Universal Updater

A single PowerShell 7 script that brings every part of a DSH installation up to date:

- **Plugins + marketplace** — reads the active profile's `package.json` (dependencies/optional/dev), checks npm / GitHub releases, installs via pnpm.
- **MCP / CLI tools** — manifest-driven (`mcp-tools.json`); npm / config / binary strategies.
- **Skills** — dynamically scans the skills directory, resolves each skill's upstream from `skill-sources.json` or the skill's own metadata, and applies the right strategy (npm / GitHub release / GitHub subtree / commit / skip). Non-standard layouts need a `subtree` hint in `skill-sources.json`.
- **Verify** — re-reads installed version/commit after every update; never claims success unless re-read matches.

Runs on **Windows / macOS / Linux** with PowerShell 7. No Windows-only commands. No DSH restart.

## Files

| File | Purpose |
|---|---|
| `scripts/dsh-all-update.ps1` | The updater (PowerShell 7) |
| `scripts/config.example.json` | Copy to `config.json` for machine-specific paths / proxy / token (gitignored) |
| `scripts/skill-sources.json` | Skill upstream overrides (only needed for non-default strategies) |
| `scripts/mcp-tools.json` | MCP/CLI tool manifest (empty by default; add the tools you installed) |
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

# Keep backups/temp from this run (default: temp auto-cleaned; backups kept on failure)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -KeepBackups
```

## Discovery model (the key design)

1. **Plugins**: every dependency in the active profile's `package.json` (dependencies + optionalDependencies + devDependencies) is a candidate. Local `file:`/`link:`/`workspace:`/alias specs are skipped as custom. npm version or GitHub tarball tag is queried automatically.
2. **Skills**: every directory in the skills root is scanned. For each:
   - `skill-sources.json` entry → use its exact strategy;
   - otherwise, auto-detect a GitHub repo from `DSH-INSTALL.md`, `INSTALL-DSH.md`, or `SKILL.md` frontmatter (`source:`/`repo:`/`repository:`/`upstream:`/`commit:`);
   - auto-detected repos probe common subtrees (`skills/<name>`, `.claude/skills/<name>`) after clone; if none matches, the item is reported as `manual` — add a `subtree` entry to `skill-sources.json`.
   - no upstream metadata → skipped (built-in / local-only skill).
3. **MCP/CLI tools**: driven by `mcp-tools.json` — intentionally empty by default so the updater works anywhere; add entries for the tools you actually installed (`kind`: `npm` / `config` / `binary`). An empty manifest prints a clear hint at runtime.

Strategies: `npm-skill`, `github-release`, `github-commit`, `github-subtree`, `skip` (localized/custom, never overwrite), `special` (self-managed).

## Hard rules

- **Never restart DSH.** Updates only land on disk; restart is the user's decision.
- **Verify before claiming success.** After update, re-read version/commit; mismatch → `failed`.
- **Cleanup.** Temp files from the current run are auto-deleted after verification; `-KeepBackups` keeps them. Skill backups are kept on failure and cleaned only on success. Failed runs never lose this run's backup.
- **Token safety.** GitHub token is read from `$env:GH_TOKEN` or `githubTokenFile` (default `~/.dsh/secrets/github.token`); never printed, never embedded into clone URLs (uses git extraheader).
- **Proxy-aware.** Only sets `HTTPS_PROXY`/`HTTP_PROXY` when you explicitly configure `proxy`, or preserves your system env; `-NoProxy` clears them. Default: no proxy is set.
- **Cross-platform paths.** Script and manifests accept `${DSH_HOME}`, `${HOME}`, `${USERPROFILE}`, `${LOCALAPPDATA}`, `${PROGRAMFILES}` placeholders. `dshExe` is only a real DSH/Electron executable for RunAsNode; a pnpm shim is never treated as Electron.

## Install on a new machine (e.g. Mac)

1. Install PowerShell 7, git, node/npm, pnpm (`brew install --cask powershell && brew install git node && corepack enable`).
2. Clone this repo.
3. `cp scripts/config.example.json scripts/config.json`; set `githubTokenFile` to your token path and `profileDir` / `skillsRoot` if DSH home differs (default `~/.dsh`).
4. Optionally `mkdir -p ~/.dsh/secrets && printf '%s' 'TOKEN' > ~/.dsh/secrets/github.token && chmod 600 ~/.dsh/secrets/github.token`.
5. Run `pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check`; fix any `query-failed` paths.
6. Optionally install as a DSH skill: symlink/copy this folder into `~/.dsh/skills/dsh-all-update`.

## Exit codes

`0` all current / success · `1` update or verification failure · `2` check found outdated items.
