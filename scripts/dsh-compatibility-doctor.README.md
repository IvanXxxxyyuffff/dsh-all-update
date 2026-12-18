# DSH Compatibility Doctor

Diagnose and repair DSH plugin compatibility red tags / marketplace "incompatible" badges. Windows / macOS / Linux, PowerShell 7.

## The red-tag data sources (read this first)

A DSH plugin red tag can come from **two different sources**. Fixing the wrong one is why the same problem keeps coming back.

| Source | What it controls | Where it lives | Durable? |
|---|---|---|---|
| Installed manifest | Installed-card red badge, **loading gate** (plugin may be refused outright) | `<profile>/node_modules/<pkg>/package.json` → `engines.dsh` and every `@deepseek-ai/dsh*` peer/dep | Yes, until the plugin is reinstalled/upgraded |
| Discovery cache | Discover / catalog-page compatibility chips | `<profile>/.dsh-market/discovery-compatibility-v1.json.journal` | **No — 24h TTL**, official refetch overwrites it |

The loading gate uses `semver.satisfies(runtimeVersion, range, { includePrerelease: true })`. If `engines.dsh` exists it alone decides compatibility; otherwise every `@deepseek-ai/dsh` / `@deepseek-ai/dsh-*` peer must match. The marketplace UI reads the same facts from the installed manifest (`routes.js` → `manifestFacts()` → `deriveHostCompatibility()`; `client.js` → `installedRowCompatibility()`), using the journal only as a fallback.

**Therefore:** a real, durable fix means widening the ranges in the plugin's installed `package.json`. Widen only the journal and the badge returns after the cache TTL or the next refresh.

## Usage

```powershell
# 1) Read-only diagnosis: runtime version, each plugin's on-disk and cache verdicts, cache age
pwsh -NoProfile -File scripts/dsh-compatibility-doctor.ps1 -Diagnose

# 2) Preview exactly what would change (nothing written)
pwsh -NoProfile -File scripts/dsh-compatibility-doctor.ps1 -Repair -DryRun

# 3) Apply: widen in-range DSH declarations, rebuild the journal cache (with backup)
pwsh -NoProfile -File scripts/dsh-compatibility-doctor.ps1 -Repair

# 4) Verify after a DSH restart
pwsh -NoProfile -File scripts/dsh-compatibility-doctor.ps1 -Verify
```

Useful flags:

```powershell
-Repair -Packages dsh-mnemon,dsh-ops        # only these plugins
-ProfileDir ~/.dsh/profiles/desktop          # override profile
-DshInstallDir /path/to/dsh                  # override runtime source (for semver)
-NodeBin /path/to/node                       # override node executable
-Range '>=0.3.0-0 <0.4.0-0'                 # change the target coverage range
```

Exit code: `0` success, non-zero on failure. The script **never restarts DSH** — restart yourself afterwards so the loading gate and composition cache are rebuilt.

## What `-Repair` changes

1. **Installed manifests** — for every installed plugin whose DSH declaration does not satisfy the current runtime, append `>=0.3.0-0 <0.4.0-0` to `engines.dsh` / affected `@deepseek-ai/dsh*` peer or dependency ranges. Declarations that already satisfy the runtime are left untouched. Non-DSH dependencies are never touched.
2. **Discovery journal** — rebuilt from the installed manifests with widened facts and a fresh `checkedAt`; the original is copied to `.journal.bak-<timestamp>` first.

Reinstalling/upgrading a plugin overwrites its `package.json`, so re-run `-Repair` after any plugin update. When the upstream publishes a release that genuinely supports your DSH major, prefer upgrading — the script's manifest patch is a local compatibility shim.

## Output

`-Diagnose` / `-Verify` print JSON: `runtime`, `range`, and one row per plugin with `onDisk` (ok or failing declarations), `journal` (ok / missing / failing), `checkedAt`, `ageH` and `cacheExpiring`. `-Repair -DryRun` prints the exact manifest changes and journal row count without writing. `-Repair` prints backup path, changed manifests and journal row count.
