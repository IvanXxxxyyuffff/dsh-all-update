#requires -Version 7.0
<#
.SYNOPSIS
DSH plugin compatibility / marketplace red-tag doctor: diagnose, repair, verify.

.DESCRIPTION
Three diagnostic sources decide DSH plugin compatibility red tags:
  1. Installed cards/loading gate -> node_modules/<pkg>/package.json (manifestFacts)
  2. Marketplace discovery chip -> .dsh-market/discovery-compatibility-v1.json.journal (24h TTL cache)
  3. Official registry metadata -> only a real upstream release fixes it permanently

This script repairs sources 1 and 2 locally (source 2 is temporary by design).
It never restarts DSH. Restart yourself to reload manifest/composition decisions.

.EXAMPLE
pwsh -NoProfile -File dsh-compatibility-doctor.ps1 -Diagnose
pwsh -NoProfile -File dsh-compatibility-doctor.ps1 -Repair -DryRun
pwsh -NoProfile -File dsh-compatibility-doctor.ps1 -Repair
pwsh -NoProfile -File dsh-compatibility-doctor.ps1 -Verify
#>
[CmdletBinding(DefaultParameterSetName='Diagnose')]
param(
  [Parameter(ParameterSetName='Diagnose')][switch]$Diagnose,
  [Parameter(ParameterSetName='Repair')][switch]$Repair,
  [Parameter(ParameterSetName='Verify')][switch]$Verify,
  [switch]$DryRun,
  [string]$ProfileDir,
  [string]$DshInstallDir,
  [string]$NodeBin,
  [string[]]$Packages,
  [string]$Range = '>=0.3.0-0 <0.4.0-0'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Resolve-Placeholders([string]$Value) {
  if (-not $Value) { return $Value }
  $homePath = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }
  return $Value.Replace('${DSH_HOME}', $homePath).Replace('${HOME}', $HOME).Replace('${USERPROFILE}', $env:USERPROFILE)
}

$PROFILE_ROOT = if ($ProfileDir) { Resolve-Placeholders $ProfileDir } elseif ($env:DSH_PROFILE_DIR) { $env:DSH_PROFILE_DIR } else { Join-Path (if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $HOME '.dsh' }) 'profiles/desktop' }
$INSTALL_DIR = if ($DshInstallDir) { Resolve-Placeholders $DshInstallDir } elseif ($env:DSH_INSTALL_DIR) { $env:DSH_INSTALL_DIR } else { '' }
$JOURNAL = Join-Path $PROFILE_ROOT '.dsh-market/discovery-compatibility-v1.json.journal'
$NODE = if ($NodeBin) { Resolve-Placeholders $NodeBin } else { '' }

if (-not $NODE) {
  $candidates = @((Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source), 'D:\Tools\nodejs\node.exe', '/usr/local/bin/node', '/opt/homebrew/bin/node')
  foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { $NODE = $c; break } }
}

# Node helper provides real semver evaluation (PowerShell cannot reliably parse npm ranges).
$nodeHelper = Join-Path ([IO.Path]::GetTempPath()) ("dsh-compat-doctor-$PID.mjs")
$nodeHelperContent = @'
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const mode = process.argv[2];
const installDir = process.argv[3];
const profileRoot = process.argv[4];
const journalPath = process.argv[5];
const range = process.argv[6] || '>=0.3.0-0 <0.4.0-0';
const packageFilter = process.argv[7] || '';

const runtimePaths = [];
if (installDir) {
  runtimePaths.push(path.join(installDir, 'package.json'));
  runtimePaths.push(path.join(installDir, '..', 'package.json'));
}
runtimePaths.push('D:/DSH/resources/app/dsh/package.json');
runtimePaths.push('D:/DSH/resources/app.asar/dsh/package.json');

let semver = null;
for (const p of runtimePaths) {
  if (!fs.existsSync(p)) continue;
  try { semver = createRequire(p)('semver'); break; } catch {}
}
if (!semver) {
  for (const p of runtimePaths) {
    if (!fs.existsSync(p)) continue;
    try { semver = createRequire(path.join(path.dirname(p), 'node_modules/semver/package.json'))('semver'); break; } catch {}
  }
}
if (!semver) throw new Error('cannot resolve semver from DSH install; pass -DshInstallDir');

let runtime = '';
for (const p of runtimePaths) {
  if (!fs.existsSync(p)) continue;
  try { const j = JSON.parse(fs.readFileSync(p, 'utf8')); if (j.version) { runtime = j.version; break; } } catch {}
}
if (!runtime) throw new Error('cannot determine runtime version; pass -DshInstallDir');

const SAMPLES = ['0.3.0-0','0.3.0-alpha.1','0.3.0-beta.1','0.3.0-rc.1','0.3.0-rc.2','0.3.0-rc.3','0.3.0','0.3.9'];
function coversRange(r) {
  if (typeof r !== 'string' || !r.trim()) return false;
  try { return SAMPLES.every(v => semver.satisfies(v, r, { includePrerelease: true })); } catch { return false; }
}
function runtimeSatisfies(r) {
  if (typeof r !== 'string' || !r.trim()) return false;
  try { return semver.satisfies(runtime, r, { includePrerelease: true }); } catch { return false; }
}
function isHost(name) { return name === '@deepseek-ai/dsh' || name.startsWith('@deepseek-ai/dsh-'); }
function splitSegments(input) {
  const parts = String(input).split(/\s*\|\|\s*/).map(s => s.trim()).filter(Boolean);
  const out = [];
  for (const p of parts) {
    if (p === range || p === '^' + range || p === '>=0.3.0-0 <0.3.0-0') continue;
    if (/^0\.3\.0-(?:alpha|beta|rc)\.\d+$/.test(p)) continue;
    if (/^[\^~]?0\.3\.0(?:-(?:alpha|beta|rc)\.\d+)?$/.test(p)) continue;
    if (p === '<0.3.0-0') continue;
    if (p.includes('>=0.3.0-0 <0.4.0-0') || p.includes('>=0.3.0-0 <0.3.0-0')) continue;
    out.push(p);
  }
  return out;
}
function ensureRange(input) {
  if (typeof input !== 'string' || !input.trim()) return input;
  if (runtimeSatisfies(input)) return input;
  const parts = splitSegments(input);
  if (!parts.some(coversRange)) parts.push(range);
  const answer = [...new Set(parts)].join(' || ');
  if (!coversRange(answer)) throw new Error('range still incomplete: ' + input + ' -> ' + answer);
  return answer;
}
function manifestFacts(m) {
  const peers = {}, deps = {};
  for (const [n, v] of Object.entries(m.peerDependencies ?? {})) if (isHost(n) && typeof v === 'string') peers[n] = v;
  for (const [n, v] of Object.entries(m.dependencies ?? {})) if (isHost(n) && typeof v === 'string') deps[n] = v;
  const engines = m.engines?.dsh ?? m.dsh?.engines?.dsh ?? null;
  return { version: String(m.version ?? ''), enginesDsh: engines, peerDependencies: peers, dependencies: deps };
}
function readJson(p) { return JSON.parse(fs.readFileSync(p, 'utf8')); }
function listPackages() {
  const pj = readJson(path.join(profileRoot, 'package.json'));
  const names = new Set();
  for (const sec of ['dependencies','optionalDependencies','devDependencies']) for (const n of Object.keys(pj[sec] ?? {})) names.add(n);
  if (packageFilter) {
    const filtered = new Set();
    for (const n of names) if (packageFilter.split(',').some(f => n.includes(f))) filtered.add(n);
    return [...filtered].sort();
  }
  return [...names].sort();
}
function checkFacts(facts) {
  const bad = [];
  if (facts.enginesDsh && !runtimeSatisfies(facts.enginesDsh)) bad.push('engines.dsh=' + facts.enginesDsh);
  for (const [n, r] of Object.entries(facts.peerDependencies ?? {})) if (isHost(n) && !runtimeSatisfies(r)) bad.push('peer:' + n + '=' + r);
  for (const [n, r] of Object.entries(facts.dependencies ?? {})) if (isHost(n) && !runtimeSatisfies(r)) bad.push('dep:' + n + '=' + r);
  return bad;
}
function widenFacts(facts) {
  const out = structuredClone(facts);
  if (out.enginesDsh) out.enginesDsh = ensureRange(out.enginesDsh);
  for (const k of Object.keys(out.peerDependencies ?? {})) if (isHost(k)) out.peerDependencies[k] = ensureRange(out.peerDependencies[k]);
  for (const k of Object.keys(out.dependencies ?? {})) if (isHost(k)) out.dependencies[k] = ensureRange(out.dependencies[k]);
  return out;
}
function replayJournal() {
  if (!fs.existsSync(journalPath)) return new Map();
  const lines = fs.readFileSync(journalPath, 'utf8').split('\n').filter(Boolean);
  const latest = new Map();
  for (const line of lines.slice(1)) {
    try {
      const row = JSON.parse(line);
      if (!Array.isArray(row) || typeof row[0] !== 'string') continue;
      const checkedAt = Number(row[1]?.checkedAt);
      if (!Number.isFinite(checkedAt)) continue;
      const prev = latest.get(row[0]);
      if (!prev || checkedAt > prev.checkedAt) latest.set(row[0], { checkedAt, facts: row[1].facts });
    } catch {}
  }
  return latest;
}
function journalKeys(name, version) {
  return [name,
    'npm:https://registry.npmjs.org\u0000' + name + '\u0000' + version,
    'npm:https://registry.npmmirror.com\u0000' + name + '\u0000' + version];
}
function manifestPatch(m, factsWide) {
  const out = structuredClone(m);
  if (factsWide.enginesDsh) out.engines = { ...(out.engines ?? {}), dsh: factsWide.enginesDsh };
  for (const [n, r] of Object.entries(factsWide.peerDependencies ?? {})) if (isHost(n)) out.peerDependencies[n] = r;
  for (const [n, r] of Object.entries(factsWide.dependencies ?? {})) if (isHost(n)) out.dependencies[n] = r;
  return out;
}

const packages = listPackages();
if (mode === 'diagnose' || mode === 'verify') {
  const latest = replayJournal();
  const rows = [];
  for (const name of packages) {
    const mp = path.join(profileRoot, 'node_modules', name, 'package.json');
    if (!fs.existsSync(mp)) continue;
    const m = readJson(mp);
    const onDiskBad = checkFacts(manifestFacts(m));
    const keys = journalKeys(name, String(m.version ?? ''));
    const jvals = keys.map(k => latest.get(k));
    const journalBad = jvals.map(v => v ? checkFacts(v.facts ?? {}) : ['missing']);
    const checkedAt = jvals[0]?.checkedAt ?? null;
    const ageH = checkedAt ? Math.round((Date.now() - checkedAt) / 3600000) : null;
    rows.push({ package: name + '@' + m.version, onDisk: onDiskBad.length ? onDiskBad.join('; ') : 'ok',
      journal: journalBad.every(b => b.length === 0) ? 'ok' : journalBad.map(b => b.join('; ')).join(' | '),
      checkedAt, ageH, cacheExpiring: ageH !== null && ageH >= 20 });
  }
  console.log(JSON.stringify({ mode, runtime, range, profileRoot, journalPath, packages: rows }, null, 2));
} else if (mode === 'repair') {
  const apply = !process.argv.includes('--dry-run');
  const latest = replayJournal();
  const checkedAt = Date.now() + 120000;
  const manifestChanges = [], journalChanges = [];
  for (const name of packages) {
    const mp = path.join(profileRoot, 'node_modules', name, 'package.json');
    if (!fs.existsSync(mp)) continue;
    const m = readJson(mp);
    const facts = widenFacts(manifestFacts(m));
    const patched = manifestPatch(m, facts);
    if (JSON.stringify(patched) !== JSON.stringify(m)) {
      manifestChanges.push({ package: name, path: mp, before: manifestFacts(m), after: facts });
      if (apply) fs.writeFileSync(mp, JSON.stringify(patched, null, 2) + '\n', 'utf8');
    }
    for (const key of journalKeys(name, String(m.version ?? ''))) {
      journalChanges.push([key, { checkedAt, facts }]);
    }
  }
  if (apply && fs.existsSync(journalPath)) {
    const stamp = new Date().toISOString().replace(/[:.]/g, '-');
    const backup = journalPath + '.bak-' + stamp;
    fs.copyFileSync(journalPath, backup);
    const header = '{"schema":"dsh-market/discovery-compatibility-cache/v2"}';
    fs.writeFileSync(journalPath, header + '\n' + journalChanges.map(r => JSON.stringify(r) + '\n').join(''), 'utf8');
    console.log('JOURNAL_REBUILT=' + journalPath);
    console.log('JOURNAL_BACKUP=' + backup);
    console.log('NOTE=discovery cache has 24h TTL; official refetch may override this. Manifest fixes are durable.');
  }
  console.log(JSON.stringify({ mode, runtime, range, apply, manifestChanges, journalRows: journalChanges.length }, null, 2));
} else {
  throw new Error('unknown mode: ' + mode);
}
'@

[IO.File]::WriteAllText($nodeHelper, $nodeHelperContent, (New-Object Text.UTF8Encoding($false)))
try {
  if (-not (Test-Path -LiteralPath $PROFILE_ROOT -PathType Container)) { throw "profile dir not found: $PROFILE_ROOT" }
  if (-not $NODE) { throw 'node executable not found; pass -NodeBin' }
  $argsList = @()
  $mode = if ($Repair) { 'repair' } elseif ($Verify) { 'verify' } else { 'diagnose' }
  $argsList += $mode
  $argsList += $(if ($INSTALL_DIR) { $INSTALL_DIR } else { '' })
  $argsList += $PROFILE_ROOT
  $argsList += $JOURNAL
  $argsList += $Range
  $argsList += $(if ($Packages) { $Packages -join ',' } else { '' })
  if ($DryRun) { $argsList += '--dry-run' }
  & $NODE $nodeHelper @argsList
  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
} finally {
  if (Test-Path -LiteralPath $nodeHelper) { Remove-Item -LiteralPath $nodeHelper -Force -ErrorAction SilentlyContinue }
}
