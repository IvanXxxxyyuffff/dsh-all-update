# DSH Universal Updater

One-command updater for DeepSeek Harness (DSH): plugins + marketplace, MCP/CLI tools, and installed skills. Works on **Windows, macOS and Linux** (PowerShell 7).

> 中文说明与发现模型见 [SKILL.md](SKILL.md).

## Prerequisites (do this once on a new machine)

You need **PowerShell 7+**, `git`, `node`/`npm` and `pnpm`. The script detects their paths automatically, but they must be installed.

macOS (Homebrew):
```bash
brew install --cask powershell
brew install git node
corepack enable                         # provides pnpm

pwsh --version && git --version && node --version && npm --version && pnpm --version
```

Windows: install PowerShell 7 and Node.js, then `corepack enable` (or `npm i -g pnpm`).

Optional — GitHub token, only needed for private repos / higher rate limits (public queries work without it):
```bash
mkdir -p ~/.dsh/secrets
printf '%s' 'YOUR_GITHUB_TOKEN' > ~/.dsh/secrets/github.token
chmod 600 ~/.dsh/secrets/github.token     # macOS/Linux
# or: export GH_TOKEN=YOUR_GITHUB_TOKEN
```

## Quick start

```bash
git clone https://github.com/IvanXxxxyyuffff/dsh-all-update.git
cd dsh-all-update

# Optional machine-specific config (token path, proxy, custom tool paths)
cp scripts/config.example.json scripts/config.json
#   config.json is gitignored — safe to hold local paths. It contains no token itself.

# 1) health check (read-only; exit 2 if anything is outdated)
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Check

# 2) query only, no writes
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -DryRun

# 3) full update + re-read verification (never restarts DSH)
pwsh -NoProfile -File scripts/dsh-all-update.ps1
```

The script never restarts DSH. After binary/plugin/skill changes, restart DSH yourself whenever convenient.

## Useful flags

```powershell
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Scope plugins      # only plugins
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Only ppt-master    # one item
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -NoProxy            # ignore proxy env
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -KeepBackups        # keep temp/backups
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ProfileDir ~/.dsh/profiles/desktop -SkillsRoot ~/.dsh/skills
```

## Layout

```
SKILL.md                      Full usage + discovery model + hard rules
scripts/
  dsh-all-update.ps1          The updater (PowerShell 7)
  config.example.json         Copy to config.json for machine overrides
  skill-sources.json          Skill upstream overrides (only special strategies)
  mcp-tools.json              MCP/CLI tool manifest (empty by default; add your tools)
```

## Design notes

- **Generic discovery**: plugins come from the profile's `package.json` (dependencies + optional + dev); skills from a directory scan + upstream metadata auto-detection; tools from `mcp-tools.json`. New items are discovered without editing the script. Non-standard skill layouts may need a `subtree` entry in `skill-sources.json`.
- **Cross-platform**: OS is auto-detected; no Windows-only commands. `curl`/`curl.exe`, temp dir, proxy and tool paths are resolved per OS. Paths accept `${DSH_HOME}`, `${HOME}`, `${USERPROFILE}`, etc.
- **Safe by default**: re-read verification after every update; failures keep this run's backups; token never printed or embedded in URLs; `config.json` is gitignored; no proxy is set unless you configure one.
- **Compatibility doctor**: `scripts/dsh-compatibility-doctor.ps1` diagnoses/repairs the DSH plugin compatibility red tags that come from installed manifests and the 24h discovery cache. See `scripts/dsh-compatibility-doctor.README.md` for the data-source model before fixing any badge.
- **Clean**: this run's temp files are auto-removed after success; `-KeepBackups` keeps them.

## Exit codes

`0` current/success · `1` failure · `2` `-Check` found outdated items.
