# DSH Universal Updater

One-command updater for DeepSeek Harness (DSH): plugins + marketplace, MCP/CLI tools, and installed skills. Windows / macOS / Linux.

> 中文说明见 [SKILL.md](SKILL.md).

## Why this repo

Your DSH skill updater had four problems that this rewrite fixes:

| Problem | Fix |
|---|---|
| Hardcoded Windows paths (`C:\Users\XYF\...`, `D:\...`) | OS auto-detection + `${VAR}` placeholders + `config.json` |
| Skill list hardcoded | Dynamic scan of the skills root + upstream auto-detection |
| MCP tool list hardcoded | `mcp-tools.json` manifest (empty by default, portable) |
| Backups/temp pile up | This run's junk registered and auto-cleaned after verification (`-KeepBackups` to keep) |

## Quick start

```bash
# 1. clone on any machine
git clone https://github.com/IvanXxxxyyuffff/dsh-all-update.git
cd dsh-all-update

# 2. (optional) machine-specific config
cp scripts/config.example.json scripts/config.json
#   edit: githubTokenFile, proxy/noProxy, profileDir, skillsRoot if needed

# 3. health check
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check

# 4. full update + verify
pwsh -NoProfile -File scripts/dsh-all-update.ps1
```

## Layout

```
SKILL.md                      Skill instructions + full usage (中文/EN mixed)
scripts/
  dsh-all-update.ps1          The updater (PowerShell 7)
  config.example.json         Copy to config.json for machine overrides
  skill-sources.json          Skill upstream overrides (only special strategies)
  mcp-tools.json              MCP/CLI tool manifest (empty by default)
```

## Design notes

- **Generic discovery**: plugins come from `package.json`; skills from directory scan + metadata; tools from manifest. New items are picked up automatically.
- **Cross-platform**: `pwsh` 7 on Windows/macOS/Linux; no `C:\`/`D:\` literals. Token, proxy, pnpm, Node are all configurable.
- **Safe by default**: verify after update; auto-cleanup; never restarts DSH; token never printed or stored in repo.
- **Plugin/marketplace/feature updates**: the script updates installed plugin versions to latest npm/GitHub release and verifies the package.json spec changed; it does not modify DSH core internals.

## Exit codes

`0` current/success · `1` failure · `2` `-Check` found outdated.
