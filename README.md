# DSH Universal Updater

One-command updater for DeepSeek Harness (DSH): plugins + marketplace, MCP/CLI tools, and installed skills. Works on **Windows, macOS and Linux** (PowerShell 7, plus a native bash port for macOS/Linux).

> 中文说明与发现模型见 [SKILL.md](SKILL.md).

## Prerequisites (do this once on a new machine)

PowerShell 7 path: install **PowerShell 7+**, `git`, `node`/`npm` and `pnpm`. The script detects their paths automatically.

macOS (Homebrew):
```bash
brew install --cask powershell
brew install git node
corepack enable                         # provides pnpm

pwsh --version && git --version && node --version && npm --version && pnpm --version
```

Windows: install PowerShell 7 and Node.js, then `corepack enable` (or `npm i -g pnpm`).

macOS/Linux without PowerShell (bash port): needs **bash 3.2+**, `git`, `node`/`npm`, `jq`, `curl`, `tar` (and `unzip` for zip release assets). DSH's bundled `pnpm.mjs` is auto-detected; no PowerShell needed.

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

# macOS/Linux bash port (same scopes/checks, plus `discover`)
./scripts/dsh-all-update.sh --check
./scripts/dsh-all-update.sh --scope plugins,mcp,skill
./scripts/dsh-all-update.sh --dry-run
```

The script never restarts DSH. After binary/plugin/skill changes, restart DSH yourself whenever convenient.

## New capabilities

- **Bash port** (`scripts/dsh-all-update.sh`, macOS/Linux): full plugins/MCP/skills support, `pin` (fixed commit) for skill sources, binary release-asset updates, and the `discover` subcommand. Tool manifest is machine-local: copy `scripts/mcp-tools.example.windows.json` or `mcp-tools.example.mac.json` to gitignored `mcp-tools.local.json`.
- **Skill pinning**: add `"pin": "<commit>"` to a `github-commit`/`github-subtree` entry. Checks stay local and updates checkout that exact commit; the updater also reports when upstream has moved past the pin (informational). Remove `pin` to resume upstream tracking. `reverse-engineer-anything` is pinned to `326dadc`.

## Discovery

The bash port (`scripts/dsh-all-update.sh`) and the standalone Node helper (`scripts/dsh-discover.mjs`, Node 18+) can discover capability sources without changing anything:

```bash
# Skills without upstream mapping: exact-name lookup + content comparison
./scripts/dsh-all-update.sh discover upstream --limit 25
# Optional GitHub code-search fallback and high-confidence mapping write
./scripts/dsh-all-update.sh discover upstream --deep --apply

# New skills from skills.sh, and uninstalled plugins from the public catalog
./scripts/dsh-all-update.sh discover skills --query react --limit 10
./scripts/dsh-all-update.sh discover plugins --query memory --limit 10
# Direct invocation works on any OS: node scripts/dsh-discover.mjs --help
```

## Useful flags

```powershell
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Scope plugins      # only plugins
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -Only ppt-master    # one item
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -NoProxy            # ignore proxy env
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -KeepBackups        # keep temp/backups
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ProfileDir ~/.dsh/profiles/desktop -SkillsRoot ~/.dsh/skills
pwsh -NoProfile -File scripts/dsh-all-update.ps1 -ToolsFile ./my-tools.json
```

## Layout

```
SKILL.md                      Full usage + discovery model + hard rules
scripts/
  dsh-all-update.ps1          The updater (PowerShell 7)
  dsh-all-update.sh           macOS/Linux bash port (also runs discovery)
  dsh-discover.mjs            Discovery helper (Node 18+, any OS)
  config.example.json         Copy to config.json for machine overrides
  skill-sources.json          Skill upstream overrides (only special strategies)
  mcp-tools.json              Empty tracked manifest (safe on any machine)
  mcp-tools.example.windows.json / .mac.json   Copy one to mcp-tools.local.json (gitignored)
  mcp-tools.local.json        Machine-local tool manifest (gitignored)
```

## Design notes

- **Generic discovery**: plugins come from the profile's `package.json` (dependencies + optional + dev); skills from a directory scan + upstream metadata auto-detection; tools from `mcp-tools.json`. New items are discovered without editing the script. Non-standard skill layouts may need a `subtree` entry in `skill-sources.json`.
- **Pinned skills**: add `"pin":"<commit>"` to a `github-commit`/`github-subtree` source entry to freeze it at a specific commit. Checks compare the local revision to the pin without querying the remote; remove `pin` to resume auto-updates.
- **MCP manifest**: resolution order `-ToolsFile`/`--tools-file` → gitignored `mcp-tools.local.json` → empty tracked `mcp-tools.json`. Entries can be `npm` (update via npm global prefix), `binary` (check version and update from a GitHub release asset; bash updater implemented), or `config` (check only).
- **Cross-platform**: OS is auto-detected; no Windows-only commands. `curl`/`curl.exe`, temp dir, proxy and tool paths are resolved per OS. Paths accept `${DSH_HOME}`, `${HOME}`, `${USERPROFILE}`, etc.
- **Safe by default**: re-read verification after every update; failures keep this run's backups; token never printed or embedded in URLs; `config.json` is gitignored; no proxy is set unless you configure one.
- **Compatibility doctor**: `scripts/dsh-compatibility-doctor.ps1` diagnoses/repairs the DSH plugin compatibility red tags that come from installed manifests and the 24h discovery cache. See `scripts/dsh-compatibility-doctor.README.md` for the data-source model before fixing any badge.
- **Clean**: this run's temp files are auto-removed after success; `-KeepBackups` keeps them.
- **MCP smoke test**: version re-read is not enough. After an update, actually call each MCP endpoint once (agent-desktop version / firecrawl search / REA tools / web fetch) and confirm a normal response before reporting success.

## Exit codes

`0` current/success · `1` failure · `2` `-Check` found outdated items.
