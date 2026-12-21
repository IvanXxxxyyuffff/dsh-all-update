#requires -Version 7
<#
  DSH Universal Updater (cross-platform) — plugins / marketplace / MCP / skills.

  What it does
  ------------
  A, Plugins + marketplace: discover installed plugin specs from the active DSH profile's
     package.json, query npm / GitHub releases for the latest version, optionally install
     updates with pnpm.
  B, MCP / CLI tools: optional manifest-driven updates for npm-based tools (moli,
     agent-desktop, rea-agents, firecrawl-mcp, modern-web-guidance CLI, ...).
  C, Skills: dynamically scan the skills directory; resolve each skill's upstream from
     either skill-sources.json or its own metadata (DSH-INSTALL.md / SKILL.md frontmatter).
     Strategies: npm | github-release | github-commit | github-subtree | skip | special.
  D, Verify: after every update, re-read the installed version/commit; never claim success
     unless re-read matches.

  Cross-platform design
  ---------------------
  * No Windows-only path is hardcoded. DSH home, profile directory, skills root, GitHub
    token, proxy, pnpm and Node/npm are auto-detected from environment/OS with explicit
    overrides available as parameters or config files.
  * Works on Windows (PowerShell 7) and macOS/Linux (PowerShell 7, e.g. `pwsh`).
  * Skill discovery is generic: new skills with upstream metadata are picked up
    automatically; only special strategies need an explicit entry in skill-sources.json.

  Parameters
  ----------
  -Scope all|plugins|mcp|skill     only run one section (default: all)
  -Check                          check only; stdout table, exit 2 if anything outdated
  -DryRun                         query only, no install
  -NoProxy                        ignore proxy env / config
  -ProfileDir / -SkillsRoot       override auto-detected paths
  -ConfigFile                     override auto-detected config.json (see config.example.json)
  -SourcesFile                    override skill-sources.json
  -ToolsFile                      override mcp-tools.json
  -Only <name>                    update only matching plugin/skill/tool name (substring)
  -KeepBackups                    keep this run's backups and temp files (default: clean them)

  Exit codes: 0 all current / success; 1 update or verification failure; 2 check found outdated.
  This script never restarts DSH. Binary/plugin changes only land on disk; restart is manual.
#>
param(
  [ValidateSet('all','plugins','mcp','skill')][string]$Scope = 'all',
  [switch]$Check,
  [switch]$DryRun,
  [switch]$NoProxy,
  [string]$ProfileDir = '',
  [string]$SkillsRoot = '',
  [string]$ConfigFile = '',
  [string]$SourcesFile = '',
  [string]$ToolsFile = '',
  [string]$Only = '',
  [switch]$KeepBackups
)

$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

# ---------- platform + config ----------
$IsWindowsOS = $env:OS -eq 'Windows_NT' -or $IsWindows
$HomeDir = if ($env:HOME) { $env:HOME } elseif ($env:USERPROFILE) { $env:USERPROFILE } else { [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile) }
if (-not $HomeDir) { throw 'Cannot resolve home directory (set $env:HOME)' }

function Get-DshuTempRoot {
  $p = [IO.Path]::GetTempPath()
  if (-not $p -and $env:TMPDIR) { $p = $env:TMPDIR }
  if (-not $p) {
    $p = Join-Path $HomeDir '.cache/dsh-all-update/tmp'
    New-Item -ItemType Directory -Force -Path $p | Out-Null
  }
  return $p.TrimEnd([IO.Path]::DirectorySeparatorChar,[IO.Path]::AltDirectorySeparatorChar)
}
$script:TMP_ROOT = Get-DshuTempRoot

function Join-DshHome { param([string[]]$Parts) $p=$HomeDir; foreach($x in $Parts){ $p=Join-Path $p $x }; return $p }

function Get-DefaultDshHome {
  # 1) explicit env override; 2) common install locations per OS
  if ($env:DSH_HOME) { return $env:DSH_HOME }
  if ($IsWindowsOS) {
    $c = Join-DshHome @('.dsh')
    if (Test-Path $c) { return $c }
  } else {
    foreach ($c in @((Join-DshHome @('.dsh')), (Join-DshHome @('.config','dsh')))) {
      if (Test-Path $c) { return $c }
    }
  }
  return (Join-DshHome @('.dsh'))
}

$script:DshHome = Get-DefaultDshHome
$script:Config = @{}
$configPath = if ($ConfigFile) { $ConfigFile } else { Join-Path $PSScriptRoot 'config.json' }
if (Test-Path $configPath) {
  try { $script:Config = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $script:Config = @{} }
}
function Expand-PathVars {
  param([string]$Value)
  if (-not $Value) { return $Value }
  return [regex]::Replace($Value,'\$\{(\w+)\}', {
    param($m)
    switch ($m.Groups[1].Value) {
      'DSH_HOME'     { return $script:DshHome }
      'HOME'         { return $HomeDir }
      'USERPROFILE'  { return $HomeDir }
      'LOCALAPPDATA' { return $env:LOCALAPPDATA }
      'PROGRAMFILES' { return $env:ProgramFiles }
      default        { $ev=[Environment]::GetEnvironmentVariable($m.Groups[1].Value); if($ev){return $ev}; return $m.Value }
    }
  })
}
function Get-ConfigVal {
  param([string]$Key,[string]$Default)
  $p = $script:Config.PSObject.Properties[$Key]
  if ($p -and $p.Value) { return Expand-PathVars ([string]$p.Value) }
  return $Default
}
function Get-ConfigBool {
  param([string]$Key,[bool]$Default)
  $p = $script:Config.PSObject.Properties[$Key]
  if ($p) { return [bool]$p.Value }
  return $Default
}

# ---------- constants / overrides ----------
$NPM_REGISTRY = Get-ConfigVal 'npmRegistry' 'https://registry.npmjs.org'
$UA           = 'dsh-all-update/3.0'
$PROXY        = Get-ConfigVal 'proxy' ''
$script:GH_TOKEN = ''
if ($env:GH_TOKEN) { $script:GH_TOKEN = $env:GH_TOKEN }
else {
  $tf = Get-ConfigVal 'githubTokenFile' (Join-Path $script:DshHome (Join-Path 'secrets' 'github.token'))
  if (Test-Path $tf) { $script:GH_TOKEN = (Get-Content $tf -Raw).Trim() }
}

if (-not $ProfileDir) { $ProfileDir = Get-ConfigVal 'profileDir' (Join-Path $script:DshHome (Join-Path 'profiles' 'desktop')) }
if (-not $SkillsRoot) { $SkillsRoot = Get-ConfigVal 'skillsRoot' (Join-Path $script:DshHome 'skills') }

$SOURCES_JSON = if ($SourcesFile) { $SourcesFile } else { Join-Path $PSScriptRoot 'skill-sources.json' }
$LOCAL_TOOLS  = Join-Path $PSScriptRoot 'mcp-tools.local.json'
if ($ToolsFile) {
  $TOOLS_JSON = $ToolsFile
} elseif (Test-Path $LOCAL_TOOLS) {
  $TOOLS_JSON = $LOCAL_TOOLS
} else {
  $TOOLS_JSON = Join-Path $PSScriptRoot 'mcp-tools.json'
}
$BACKUP_ROOT  = Get-ConfigVal 'backupRoot' (Join-Path $script:DshHome (Join-Path 'skills-manager' 'backups'))

# pnpm.mjs: explicit config > env > per-OS install locations > PATH
$PNPM_MJS = Get-ConfigVal 'pnpmMjs' $env:PNPM_MJS
if (-not $PNPM_MJS) {
  $candidates = @()
  if ($IsWindowsOS) {
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs/dsh/resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs') }
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'DSH/resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs') }
    # DSH 0.3.x: derive the install root from the running Electron exe / DSH_INSTALL_DIR
    if ($env:DSH_NODE_EXECUTABLE) {
      $exeDir = Split-Path $env:DSH_NODE_EXECUTABLE -Parent
      if ($exeDir) { $candidates += (Join-Path $exeDir 'resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs') }
    }
    if ($env:DSH_INSTALL_DIR) {
      $root = $env:DSH_INSTALL_DIR
      for ($i = 0; $i -lt 6; $i++) {
        $cand = Join-Path $root 'resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs'
        if (Test-Path $cand) { $candidates += $cand; break }
        $parent = Split-Path $root -Parent
        if (-not $parent -or $parent -eq $root) { break }
        $root = $parent
      }
    }
  } else {
    if ($env:DSH_HOME) { $candidates += (Join-Path $env:DSH_HOME 'resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs') }
    if ($env:DSH_INSTALL_DIR) { $candidates += (Join-Path $env:DSH_INSTALL_DIR 'resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs') }
    $candidates += @('/Applications/DeepSeek Harness.app/Contents/Resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs',
                     '/opt/homebrew/lib/node_modules/pnpm/bin/pnpm.cjs')
  }
  foreach ($c in $candidates) {
    if ($c -and (Test-Path $c)) { $PNPM_MJS = $c; break }
  }
}
# dshExe is ONLY an Electron/DSH executable for RunAsNode; never auto-detect pnpm here.
$DSH_EXE = Get-ConfigVal 'dshExe' $env:DSH_EXE
$PNPM_CMD = Get-ConfigVal 'pnpmCommand' $env:PNPM_CMD
if (-not $PNPM_CMD) {
  $cmd = Get-Command pnpm -CommandType Application,ExternalScript -ErrorAction SilentlyContinue
  if ($cmd) { $PNPM_CMD = $cmd.Source }
  if (-not $PNPM_CMD) {
    foreach ($c in @('/opt/homebrew/bin/pnpm','/usr/local/bin/pnpm')) {
      if (Test-Path -LiteralPath $c -PathType Leaf) { $PNPM_CMD = $c; break }
    }
  }
}
$NODE_BIN = Get-ConfigVal 'nodeBin' ''
if (-not $NODE_BIN) {
  try { $cmd = Get-Command node -ErrorAction SilentlyContinue; if ($cmd) { $NODE_BIN = $cmd.Source } } catch {}
}
$NPM_CLI = Get-ConfigVal 'npmCli' ''
if (-not $NPM_CLI) {
  try {
    # Prefer a real executable over the PowerShell shim: node must never be handed npm.ps1.
    $cmd = Get-Command npm -All -ErrorAction SilentlyContinue |
      Sort-Object { if ($_.CommandType -eq 'Application' -and $_.Name -notmatch '\.ps1$') { 0 } elseif ($_.Name -match '\.cmd$') { 1 } else { 2 } } |
      Select-Object -First 1
    if ($cmd) {
      $NPM_CLI = $cmd.Source
      if ($IsWindowsOS -and $NPM_CLI -match '\.(cmd|ps1)$') {
        $candidate = Join-Path (Split-Path $NPM_CLI -Parent) 'node_modules/npm/bin/npm-cli.js'
        if (Test-Path $candidate) { $NPM_CLI = $candidate }
      }
    }
  } catch {}
}

# ---------- proxy (only override when explicitly configured; never hijack system env) ----------
if ($NoProxy -or (Get-ConfigBool 'noProxy' $false)) {
  Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue
  Remove-Item Env:HTTP_PROXY  -ErrorAction SilentlyContinue
} elseif ($PROXY) {
  $env:HTTPS_PROXY = $PROXY; $env:HTTP_PROXY = $PROXY
}

$script:RESULTS = New-Object System.Collections.Generic.List[object]
$script:JUNK_DIRS = New-Object System.Collections.Generic.List[string]
$script:JUNK_FILES = New-Object System.Collections.Generic.List[string]
$script:BACKUP_DIRS = New-Object System.Collections.Generic.List[string]

function Reg-JunkDir  { param([string]$Path) if ($Path -and -not $script:JUNK_DIRS.Contains($Path))  { $script:JUNK_DIRS.Add($Path) } }
function Reg-JunkFile { param([string]$Path) if ($Path -and -not $script:JUNK_FILES.Contains($Path)) { $script:JUNK_FILES.Add($Path) } }
function Reg-BackupDir { param([string]$Path) if ($Path -and -not $script:BACKUP_DIRS.Contains($Path)) { $script:BACKUP_DIRS.Add($Path) } }
function Clear-RunJunk {
  param([switch]$IncludeBackups)
  if ($KeepBackups) { Write-Host "`n  (keeping backups/temp files: -KeepBackups)" -ForegroundColor DarkGray; return }
  $dc=0; $fc=0
  foreach ($d in $script:JUNK_DIRS) {
    if (Test-Path -LiteralPath $d) { try { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction Stop; $dc++ } catch { Write-Host "  cleanup failed: $d ($($_.Exception.Message))" -ForegroundColor DarkYellow } }
  }
  if ($IncludeBackups) {
    foreach ($d in $script:BACKUP_DIRS) {
      if (Test-Path -LiteralPath $d) { try { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction Stop; $dc++ } catch { Write-Host "  cleanup failed: $d ($($_.Exception.Message))" -ForegroundColor DarkYellow } }
    }
  }
  foreach ($f in $script:JUNK_FILES) {
    if (Test-Path -LiteralPath $f) { try { Remove-Item -LiteralPath $f -Force -ErrorAction Stop; $fc++ } catch { Write-Host "  cleanup failed: $f ($($_.Exception.Message))" -ForegroundColor DarkYellow } }
  }
  if ($dc -or $fc) { Write-Host "`n  cleaned this run's temp/backups: $dc dirs, $fc files" -ForegroundColor DarkGray }
}

# ---------- helpers ----------
function Add-Row {
  param([string]$Group,[string]$Item,[string]$Local,[string]$Latest,[string]$Status,[string]$Note='')
  $script:RESULTS.Add([pscustomobject]@{ Group=$Group; Item=$Item; Local=$Local; Latest=$Latest; Status=$Status; Note=$Note })
  $color = switch ($Status) {
    'current' {'Green'} 'updated' {'Green'} 'skipped' {'DarkGray'} 'custom' {'DarkGray'}
    'outdated' {'Yellow'} 'query-failed' {'Red'} 'failed' {'Red'} 'error' {'Red'} default {'White'}
  }
  Write-Host ("  [{0,-18}] {1,-28} {2,-12} -> {3,-12} {4}" -f $Group,$Item,$Local,$Latest,$Status) -ForegroundColor $color
}
function Print-Table { $script:RESULTS | Format-Table -AutoSize | Out-String | Write-Output }

function Invoke-CurlJson {
  param([string]$Url,[switch]$Auth)
  $curlArgs = @('-sS','--max-time','25','-H',"User-Agent: $UA")
  if ($IsWindowsOS) { $curlArgs += '--ssl-no-revoke' }
  if ($Auth -and $script:GH_TOKEN) { $curlArgs += @('-H',"Authorization: Bearer $script:GH_TOKEN") }
  $curlArgs += $Url
  $curlBin = if ($IsWindowsOS) { 'curl.exe' } else { 'curl' }
  try { $out = & $curlBin @curlArgs 2>$null } catch { return $null }
  if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
  try { return ($out -join "`n" | ConvertFrom-Json) } catch { return $null }
}
function Invoke-CurlDownload {
  param([string]$Url,[string]$Out,[int]$TimeoutSec=120,[switch]$Follow)
  $curlArgs = @('-sS','--max-time',"$TimeoutSec")
  if ($Follow) { $curlArgs += '-L' }
  if ($IsWindowsOS) { $curlArgs += '--ssl-no-revoke' }
  $curlArgs += @('-H',"User-Agent: $UA",'-o',$Out,$Url)
  $curlBin = if ($IsWindowsOS) { 'curl.exe' } else { 'curl' }
  try { & $curlBin @curlArgs 2>$null | Out-Null; return ($LASTEXITCODE -eq 0) } catch { return $false }
}
function NpmLatest {
  param([string]$Pkg)
  $enc = [uri]::EscapeDataString($Pkg).Replace('%40','@').Replace('%2F','/')
  $j = Invoke-CurlJson -Url "$NPM_REGISTRY/$enc/latest"
  if ($j -and $j.version) { return [string]$j.version }
  return $null
}
function LocalNpmVer {
  param([string]$Dir)
  $pj = Join-Path $Dir 'package.json'
  if (-not (Test-Path $pj)) { return $null }
  try { $j = Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json; return [string]$j.version } catch { return $null }
}
function GhLatestTag {
  param([string]$Repo)
  $j = Invoke-CurlJson -Url "https://api.github.com/repos/$Repo/releases/latest" -Auth
  if ($j -and $j.tag_name) { return [string]$j.tag_name }
  return $null
}
function GhLatestCommit {
  param([string]$Repo)
  $j = Invoke-CurlJson -Url "https://api.github.com/repos/$Repo/commits?per_page=1" -Auth
  if ($j -and $j[0].sha) { return $j[0].sha.Substring(0,7) }
  return $null
}
function GhReleaseAsset {
  param([string]$Repo,[string]$Pattern)
  $j = Invoke-CurlJson -Url "https://api.github.com/repos/$Repo/releases/latest" -Auth
  if (-not $j -or -not $j.assets) { return $null }
  foreach ($a in $j.assets) { if ($a.name -like $Pattern) { return @{ name=$a.name; url=$a.browser_download_url } } }
  return $null
}
function Get-FieldVer {
  param([string]$Path,[string]$Regex)
  if (-not (Test-Path $Path)) { return '' }
  $txt = Get-Content $Path -Raw -Encoding UTF8
  $m = [regex]::Match($txt,$Regex)
  if ($m.Success) { return $m.Groups[1].Value }
  return ''
}
function LocalSkillVer {
  param([string]$Dir,[string]$From)
  if ($From -match '^SKILL\.md:(.+)$') {
    return Get-FieldVer (Join-Path $Dir 'SKILL.md') ("(?m)^\s*$($Matches[1]):\s*['\""]?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)")
  }
  if ($From -eq 'commit' -or $From -eq 'DSH-INSTALL.md:commit') {
    $revFile = Join-Path $HomeDir ".skill-store/.upstream-revs/$(Split-Path -Leaf $Dir)"
    if (Test-Path $revFile) {
      $rv = (Get-Content $revFile -Raw -ErrorAction SilentlyContinue).Trim()
      if ($rv.Length -ge 7) { return $rv.Substring(0,7) }
    }
    $pat = '(?i)(?:clone commit|克隆提交|commit)[：`\s]*([0-9a-f]{7})'
    $v = ''
    foreach ($fn in @('DSH-INSTALL.md','INSTALL-DSH.md','SKILL.md')) { $v = Get-FieldVer (Join-Path $Dir $fn) $pat; if ($v) { break } }
    return $v
  }
  return ''
}

function Test-CommandOrPath {
  param([string]$Command)
  if (-not $Command) { return $false }
  if ($Command -match '[/\\]') { return (Test-Path -LiteralPath $Command -PathType Leaf) }
  return [bool](Get-Command $Command -CommandType Application,ExternalScript -ErrorAction SilentlyContinue)
}
function PnpmAdd {
  param([string[]]$Specs,[string]$WorkDir)
  # Only a real DSH/Electron exe may use --expose-internals. Never treat a pnpm shim as Electron.
  if ($DSH_EXE -and (Test-CommandOrPath $DSH_EXE) -and $PNPM_MJS -and (Test-Path -LiteralPath $PNPM_MJS)) {
    $oldElectron = $env:ELECTRON_RUN_AS_NODE
    $env:ELECTRON_RUN_AS_NODE = '1'
    Push-Location $WorkDir
    try {
      $pnpmArgs = @('--expose-internals',$PNPM_MJS,'add') + $Specs + @('--registry',$NPM_REGISTRY)
      & $DSH_EXE @pnpmArgs 2>&1 | ForEach-Object { Write-Host ("    " + $_) -ForegroundColor DarkGray }
      return ($LASTEXITCODE -eq 0)
    } finally {
      Pop-Location
      if ($null -eq $oldElectron) { Remove-Item Env:ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
      else { $env:ELECTRON_RUN_AS_NODE = $oldElectron }
    }
  }
  if ($PNPM_MJS) {
    $node = if ($NODE_BIN -and (Test-CommandOrPath $NODE_BIN)) { $NODE_BIN } else { 'node' }
    Push-Location $WorkDir
    try {
      & $node $PNPM_MJS add @Specs --registry $NPM_REGISTRY 2>&1 | ForEach-Object { Write-Host ("    " + $_) -ForegroundColor DarkGray }
      return ($LASTEXITCODE -eq 0)
    } finally { Pop-Location }
  }
  if ($PNPM_CMD -and (Test-CommandOrPath $PNPM_CMD)) {
    Push-Location $WorkDir
    try {
      & $PNPM_CMD add @Specs --registry $NPM_REGISTRY 2>&1 | ForEach-Object { Write-Host ("    " + $_) -ForegroundColor DarkGray }
      return ($LASTEXITCODE -eq 0)
    } finally { Pop-Location }
  }
  Write-Host '  pnpm not found (config pnpmMjs / pnpmCommand / dshExe / PATH)' -ForegroundColor Red
  return $false
}

function NpmInstallGlobal {
  param([string]$Pkg,[string]$Version,[string]$Prefix)
  $spec = "$Pkg@$Version"
  if ($NPM_CLI -and $NODE_BIN -and (Test-Path $NPM_CLI)) {
    & $NODE_BIN $NPM_CLI install -g $spec $(if($Prefix){@('--prefix',$Prefix)}) --registry=$NPM_REGISTRY --no-audit --no-fund 2>&1 | ForEach-Object { Write-Host ("    "+$_) -ForegroundColor DarkGray }
    return ($LASTEXITCODE -eq 0)
  }
  $cmd = Get-Command npm -ErrorAction SilentlyContinue
  if ($cmd) {
    $exe = if ($IsWindowsOS) { (Get-Command npm.cmd -ErrorAction SilentlyContinue).Source } else { $cmd.Source }
    if (-not $exe) { $exe = $cmd.Source }
    & $exe install -g $spec $(if($Prefix){@('--prefix',$Prefix)}) --registry=$NPM_REGISTRY --no-audit --no-fund 2>&1 | ForEach-Object { Write-Host ("    "+$_) -ForegroundColor DarkGray }
    return ($LASTEXITCODE -eq 0)
  }
  Write-Host '  npm not found (PATH)' -ForegroundColor Red
  return $false
}

# ---------- generic skill source discovery ----------
function Get-SourcesConfig {
  if (Test-Path $SOURCES_JSON) {
    try { return (Get-Content $SOURCES_JSON -Raw -Encoding UTF8 | ConvertFrom-Json).entries } catch { return @{} }
  }
  return @{}
}
function Resolve-SkillSubtree {
  param([string]$Stage,[string]$Name)
  foreach ($candidate in @("skills/$Name",".claude/skills/$Name","$Name",'')) {
    $p = if ($candidate) { Join-Path $Stage $candidate } else { $Stage }
    if (Test-Path (Join-Path $p 'SKILL.md')) { return $candidate }
  }
  return $null
}
function Git-CloneWithToken {
  param([string]$Repo,[string]$Stage)
  if ($script:GH_TOKEN) {
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$($script:GH_TOKEN)"))
    & git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $basic" clone --depth 1 "https://github.com/$Repo.git" $Stage 2>&1 | Out-Null
  } else {
    & git clone --depth 1 "https://github.com/$Repo.git" $Stage 2>&1 | Out-Null
  }
  return ($LASTEXITCODE -eq 0)
}
function Detect-SkillSource {
  param([string]$Dir,[string]$Name)
  $repo = ''
  foreach ($fn in 'DSH-INSTALL.md','INSTALL-DSH.md') {
    $f = Join-Path $Dir $fn
    if (Test-Path $f) {
      $txt = Get-Content $f -Raw -Encoding UTF8
      $m = [regex]::Match($txt,'github\.com/([\w.-]+/[\w.-]+)')
      if ($m.Success) { $repo = $m.Groups[1].Value; break }
      $m2 = [regex]::Match($txt,'(?m)^(?:upstream|repo|repository)[：:]\s*([\w.-]+/[\w.-]+)')
      if ($m2.Success) { $repo = $m2.Groups[1].Value; break }
    }
  }
  if (-not $repo) {
    $f = Join-Path $Dir 'SKILL.md'
    if (Test-Path $f) {
      $txt = Get-Content $f -Raw -Encoding UTF8
      $m = [regex]::Match($txt,'(?im)^(?:source|repository|homepage|upstream|repo)\s*:\s*["'']?(?:https?://github\.com/)?([\w.-]+/[\w.-]+)')
      if ($m.Success) { $repo = $m.Groups[1].Value }
    }
    if (-not $repo) {
      foreach ($fn in 'DSH-INSTALL.md','INSTALL-DSH.md','SKILL.md') {
        $f = Join-Path $Dir $fn
        if (-not (Test-Path $f)) { continue }
        $m = [regex]::Match((Get-Content $f -Raw -Encoding UTF8),'(?im)(?:clone commit|克隆提交|commit)\s*[:：]?\s*`?(?:https?://github\.com/)?([\w.-]+/[\w.-]+)')
        if ($m.Success) { $repo = $m.Groups[1].Value; break }
      }
    }
  }
  if (-not $repo) { return $null }
  return @{ repo=$repo; subtreeGuess="skills/$Name"; auto=$true }
}

# =====================================================================
# A. Plugins + marketplace
# =====================================================================
function Check-Plugins {
  Write-Host "`n=== A. Plugins / marketplace (profile: $ProfileDir) ===" -ForegroundColor Cyan
  $pj = Join-Path $ProfileDir 'package.json'
  if (-not (Test-Path $pj)) { Add-Row 'plugin' 'profile' '-' '-' 'error' 'package.json not found'; return }
  $pkgJson = Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json
  $deps = @{}
  foreach ($section in @('dependencies','optionalDependencies','devDependencies')) {
    if ($pkgJson.PSObject.Properties[$section] -and $pkgJson.$section) {
      foreach ($dp in $pkgJson.$section.PSObject.Properties) { $deps[$dp.Name] = [string]$dp.Value }
    }
  }
  if ($deps.Count -eq 0) { Add-Row 'plugin' 'profile' '-' '-' 'error' 'no dependencies'; return }
  foreach ($key in ($deps.Keys | Sort-Object)) {
    $name = $key
    if ($Only -and $name -notlike "*$Only*") { continue }
    $localSpec = $deps[$key]
    if ($localSpec -match '^(file:|link:|workspace:|npm:|git\+|git@)') { Add-Row 'plugin' $name $localSpec '-' 'skipped' 'local/alias spec'; continue }
    $isTarball = $localSpec -match '^https?://'
    if ($isTarball) {
      $repo = ''
      if ($localSpec -match 'github\.com/([\w.-]+/[\w.-]+)/releases') { $repo = $Matches[1] }
      $tag = if ($repo) { GhLatestTag $repo } else { $null }
      $localTag = ''
      if ($localSpec -match '/(v?\d+\.\d+\.\d+[^/]*)/') { $localTag = $Matches[1] }
      $latest = $tag
      $st = if (-not $tag) {'query-failed'} elseif ($localTag -eq $tag -or $localSpec -match [regex]::Escape($tag)) {'current'} else {'outdated'}
      Add-Row 'plugin' $name $localTag $latest $st 'GitHub tarball'
      if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
        $asset = GhReleaseAsset -Repo $repo -Pattern '*.tgz'
        if ($asset) {
          $ok = PnpmAdd -Specs @($asset.url) -WorkDir $ProfileDir
          if ($ok) { Add-Row 'plugin' "$name verify" $localTag $latest 'updated' 'pnpm tarball' }
          else { Add-Row 'plugin' "$name verify" '-' '-' 'failed' 'pnpm add failed' }
        } else { Add-Row 'plugin' "$name verify" '-' '-' 'failed' 'no .tgz asset' }
      }
    } else {
      $localVer = $localSpec -replace '^[\^~>=< ]+',''
      $latest = NpmLatest $name
      $st = if (-not $latest) {'query-failed'} elseif ($localVer -eq $latest) {'current'} else {'outdated'}
      Add-Row 'plugin' $name $localVer $latest $st
      if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
        $ok = PnpmAdd -Specs @("$name@$latest") -WorkDir $ProfileDir
        $pjNow = Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json
        $now = ''
        foreach ($section in @('dependencies','optionalDependencies','devDependencies')) {
          if ($pjNow.PSObject.Properties[$section] -and $pjNow.$section.PSObject.Properties[$name]) { $now = [string]$pjNow.$section.$name; break }
        }
        $now = $now -replace '^[\^~>=< ]+',''
        if ($ok -and $now -eq $latest) { Add-Row 'plugin' "$name verify" $now $latest 'updated' 'pnpm + reread' }
        else { Add-Row 'plugin' "$name verify" $now $latest 'failed' "pnpm ok=$ok, reread=$now" }
      }
    }
  }
}

# =====================================================================
# B. MCP / CLI tools (manifest-driven)
# =====================================================================
function Check-Mcp {
  Write-Host "`n=== B. MCP / CLI tools ===" -ForegroundColor Cyan
  if (-not (Test-Path $TOOLS_JSON)) { Add-Row 'mcp' 'manifest' '-' '-' 'skipped' 'mcp-tools.json not found'; return }
  try { $manifest = Get-Content $TOOLS_JSON -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Add-Row 'mcp' 'manifest' '-' '-' 'error' 'bad json'; return }
  if (-not $manifest.entries -or @($manifest.entries).Count -eq 0) {
    Add-Row 'mcp' 'manifest' '0' '-' 'skipped' 'no entries; add installed MCP/CLI tools to mcp-tools.json (kind: npm/config/binary)'
    return
  }
  foreach ($t in $manifest.entries) {
    $name = [string]$t.name
    if ($Only -and $name -notlike "*$Only*") { continue }
    $kind = [string]$t.kind
    $localPath = Expand-PathVars ([string]$t.local)
    if ($localPath -and -not (Test-Path $localPath)) {
      # try resolve by command on PATH
      try { $cmd = Get-Command ([IO.Path]::GetFileNameWithoutExtension($localPath)) -ErrorAction SilentlyContinue; if ($cmd) { $localPath = $cmd.Source } } catch {}
    }
    $local=''; $latest=$null
    if ($kind -eq 'npm') {
      $local = LocalNpmVer $localPath
      $latest = NpmLatest ([string]$t.pkg)
    } elseif ($kind -eq 'config') {
      $local = Get-FieldVer $localPath '"version"\s*:\s*"([^"]+)"'
      $latest = (GhLatestTag ([string]$t.repo)) -replace '^v',''
    } elseif ($kind -eq 'binary') {
      if ($localPath -and (Test-Path $localPath)) { $local = ((& $localPath --version 2>$null | Select-Object -First 1) -replace '(?i)^[a-z-]+\s*','') }
      $latest = (GhLatestTag ([string]$t.repo)) -replace '^v',''
    } else {
      Add-Row 'mcp' $name '-' '-' 'skipped' "unknown kind=$kind"; continue
    }
    $st = if (-not $latest) {'query-failed'} elseif ($local -eq $latest) {'current'} else {'outdated'}
    Add-Row 'mcp' $name $local $latest $st
    if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
      if ($kind -eq 'npm') {
        $ok = NpmInstallGlobal -Pkg ([string]$t.pkg) -Version $latest -Prefix ([string]$t.prefix)
        $now = LocalNpmVer $localPath
        Add-Row 'mcp' "$name verify" $now $latest $(if($now -eq $latest){'updated'}else{'failed'}) 'npm install + reread'
      } elseif ($kind -eq 'binary' -and $t.asset) {
        $rel = Invoke-CurlJson -Url "https://api.github.com/repos/$($t.repo)/releases/latest" -Auth
        $dl = $null
        if ($rel -and $rel.assets) { foreach ($a in $rel.assets) { if ($a.name -like ([string]$t.asset)) { $dl = $a.browser_download_url; break } } }
        $done=$false
        if ($dl) {
          $zip = Join-Path $script:TMP_ROOT "dshu-$name-$latest.zip"; Reg-JunkFile $zip
          $dlOk = Invoke-CurlDownload -Url $dl -Out $zip -Follow
          $ext = Join-Path $script:TMP_ROOT "dshu-$name-ext-$latest"; Reg-JunkDir $ext
          if (Test-Path $ext) { Remove-Item $ext -Recurse -Force -ErrorAction SilentlyContinue }
          if ($dlOk -and (Test-Path $zip)) {
            New-Item -ItemType Directory -Force -Path $ext | Out-Null
            if ([string]$t.asset -match '\.tgz$|\.tar\.gz$') { & tar -xzf $zip -C $ext 2>$null }
            else { Expand-Archive -LiteralPath $zip -DestinationPath $ext -Force }
            $bin = Get-ChildItem -LiteralPath $ext -Recurse -File -Filter ([string]$t.binname) | Select-Object -First 1
            if ($bin) {
              for ($i=0; $i -lt 3; $i++) { try { Copy-Item -LiteralPath $bin.FullName -Destination $localPath -Force -ErrorAction Stop; $done=$true; break } catch { Start-Sleep -Milliseconds 800 } }
              if (-not $done) {
                $newDest = if ($IsWindowsOS -and $localPath -match '\.exe$') { $localPath -replace '\.exe$','-new.exe' } else { "$localPath-new" }
                Copy-Item -LiteralPath $bin.FullName -Destination $newDest -Force
                Add-Row 'mcp' "$name verify" '-' $latest 'manual' "new binary at $newDest"
                $done=$true
              } else {
                $now = ((& $localPath --version 2>$null | Select-Object -First 1) -replace '(?i)^[a-z-]+\s*','')
                Add-Row 'mcp' "$name verify" $now $latest $(if($now -eq $latest){'updated'}else{'failed'}) 'release asset + reread'
              }
            }
          }
        }
        if (-not $done) { Add-Row 'mcp' "$name verify" '-' $latest 'failed' "release asset failed (asset=$($t.asset))" }
      } else {
        Add-Row 'mcp' "$name verify" '-' '-' 'skipped' 'config/binary tool needs manual update'
      }
    }
  }
}

# =====================================================================
# C. Skills: discovery + strategies
# =====================================================================
function Backup-Skill {
  param([string]$Dir,[string]$Name)
  $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
  $bakRoot = Join-Path $BACKUP_ROOT "dsh-all-update-$stamp"
  $dest = Join-Path $bakRoot $Name
  New-Item -ItemType Directory -Force -Path $dest | Out-Null
  Copy-Item -Path (Join-Path $Dir '*') -Destination $dest -Recurse -Force -ErrorAction SilentlyContinue
  Reg-BackupDir $bakRoot
  return $dest
}
function Copy-SkillContent {
  param([string]$Src,[string]$Dst,[string[]]$Keep)
  $keepTmp = Join-Path $script:TMP_ROOT "dshu-keep-$(Get-Random)"; Reg-JunkDir $keepTmp
  New-Item -ItemType Directory -Force -Path $keepTmp | Out-Null
  foreach ($k in $Keep) { $kp=Join-Path $Dst $k; if(Test-Path $kp){ Copy-Item $kp $keepTmp -Recurse -Force } }
  Get-ChildItem -LiteralPath $Dst -Force | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
  Get-ChildItem -LiteralPath $Src -Force | Copy-Item -Destination $Dst -Recurse -Force
  foreach ($k in $Keep) { $kp=Join-Path $keepTmp $k; if(Test-Path $kp){ Copy-Item $kp (Join-Path $Dst $k) -Recurse -Force } }
  Remove-Item $keepTmp -Recurse -Force -ErrorAction SilentlyContinue
}
function Update-SubtreeSkill {
  param([string]$Dir,[string]$Name,[string]$Repo,[string]$Subtree,[string[]]$Keep)
  $stage = Join-Path $script:TMP_ROOT "dshu-$Name-$(Get-Random)"; Reg-JunkDir $stage
  try {
    if (-not (Git-CloneWithToken -Repo $Repo -Stage $stage)) { return @{ ok=$false; err='git clone failed' } }
    $src = if ($Subtree) { Join-Path $stage $Subtree } else { $stage }
    if (-not (Test-Path $src)) { return @{ ok=$false; err="subtree missing: $Subtree" } }
    $bak = Backup-Skill -Dir $Dir -Name $Name
    Copy-SkillContent -Src $src -Dst $Dir -Keep $Keep
    return @{ ok=$true; bak=$bak; err='' }
  } catch { return @{ ok=$false; err=$_.Exception.Message } }
  finally { if(Test-Path $stage){ Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue } }
}
function Find-ContentRoot {
  param([string]$Root)
  $c=$Root
  for($i=0;$i -lt 5;$i++){
    if(Test-Path (Join-Path $c 'SKILL.md')){ return $c }
    $subs=@(Get-ChildItem -LiteralPath $c -Directory -ErrorAction SilentlyContinue)
    if($subs.Count -eq 1){ $c=$subs[0].FullName } else { break }
  }
  return $null
}

function Check-Skills {
  Write-Host "`n=== C. Skills (scanning $SkillsRoot) ===" -ForegroundColor Cyan
  if (-not (Test-Path $SkillsRoot)) { Add-Row 'skill' 'skillsRoot' '-' '-' 'error' 'directory not found'; return }
  $cfg = Get-SourcesConfig
  $dirs = Get-ChildItem -LiteralPath $SkillsRoot -Directory | Sort-Object Name
  foreach ($d in $dirs) {
    $name = $d.Name
    if ($Only -and $name -notlike "*$Only*") { continue }
    $entry = $cfg.PSObject.Properties[$name]
    $src = if ($entry) { $entry.Value } else { Detect-SkillSource -Dir $d.FullName -Name $name }
    if (-not $src) { Add-Row 'skill' $name '-' '-' 'skipped' 'no upstream metadata'; continue }

    $strategy = if ($src.PSObject.Properties['strategy']) { [string]$src.strategy } else { 'github-subtree' }
    if ($strategy -eq 'skip')    { Add-Row 'skill' $name '-' '-' 'custom' $(if($src.note){$src.note}else{'config skip'}); continue }
    if ($strategy -eq 'special') { Add-Row 'skill' $name '-' '-' 'skipped' $(if($src.note){$src.note}else{'special: self-managed'}); continue }

    $repo = [string]$src.repo
    $from = if ($src.PSObject.Properties['version_from']) { [string]$src.version_from } else { 'commit' }
    $pin = if ($src.PSObject.Properties['pin']) { ([string]$src.pin).Trim() } else { '' }
    $local = LocalSkillVer -Dir $d.FullName -From $from
    $keep = @(); if ($src.PSObject.Properties['keep']) { $keep = @($src.keep) }

    if ($strategy -eq 'npm-skill') {
      $pkg=[string]$src.pkg; $latest=NpmLatest $pkg
      $st = if (-not $latest) {'query-failed'} elseif ($local -eq $latest) {'current'} else {'outdated'}
      Add-Row 'skill' $name $local $latest $st "npm $pkg"
      if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
        $meta=Invoke-CurlJson -Url "$NPM_REGISTRY/$([uri]::EscapeDataString($pkg).Replace('%40','@').Replace('%2F','/'))/latest"
        $tarball=if($meta -and $meta.dist){[string]$meta.dist.tarball}else{''}
        if ($tarball) {
          $stage=Join-Path $script:TMP_ROOT "dshu-npm-$name-$(Get-Random)"; Reg-JunkDir $stage
          $zip=Join-Path $script:TMP_ROOT "dshu-$name-$(Get-Random).tgz"; Reg-JunkFile $zip
          $dlOk = Invoke-CurlDownload -Url $tarball -Out $zip -Follow
          New-Item -ItemType Directory -Force -Path $stage|Out-Null
          if ($dlOk) { & tar -xzf $zip -C $stage 2>$null }
          $root=Join-Path $stage 'package'; if(-not (Test-Path (Join-Path $root 'SKILL.md'))){$root=$stage}
          $bak=Backup-Skill -Dir $d.FullName -Name $name
          Copy-SkillContent -Src $root -Dst $d.FullName -Keep $keep
          $now=LocalSkillVer -Dir $d.FullName -From $from
          Add-Row 'skill' "$name verify" $now $latest $(if($now -eq $latest){'updated'}else{'failed'}) "npm tarball; backup=$bak"
        } else { Add-Row 'skill' "$name verify" '-' '-' 'failed' 'npm tarball fetch failed' }
      }
      continue
    }

    if (-not $repo) { Add-Row 'skill' $name '-' '-' 'error' 'source missing repo'; continue }

    if ($strategy -eq 'github-release') {
      $tag=GhLatestTag $repo; $latest=$tag -replace '^v',''
      $st = if (-not $tag) {'query-failed'} elseif ($local -eq $latest) {'current'} else {'outdated'}
      Add-Row 'skill' $name $local $latest $st "release $tag"
      if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
        $pattern = if ($src.PSObject.Properties['asset_pattern']) { [string]$src.asset_pattern -replace '\{version\}',$latest } else { "*$latest*.zip" }
        $asset = GhReleaseAsset -Repo $repo -Pattern $pattern
        if ($asset) {
          $zip=Join-Path $script:TMP_ROOT "dshu-$name-$(Get-Random).zip"; Reg-JunkFile $zip
          $dlOk = Invoke-CurlDownload -Url $asset.url -Out $zip -TimeoutSec 120 -Follow
          if ($dlOk -and (Test-Path $zip) -and (Get-Item $zip).Length -gt 1000) {
            $ext=Join-Path $script:TMP_ROOT "dshu-$name-ext-$(Get-Random)"; Reg-JunkDir $ext
            New-Item -ItemType Directory -Force -Path $ext|Out-Null
            Expand-Archive -LiteralPath $zip -DestinationPath $ext -Force
            $root=Find-ContentRoot $ext
            if ($root) {
              $bak=Backup-Skill -Dir $d.FullName -Name $name
              Copy-SkillContent -Src $root -Dst $d.FullName -Keep $keep
              $now=LocalSkillVer -Dir $d.FullName -From $from
              Add-Row 'skill' "$name verify" $now $latest $(if($now -eq $latest){'updated'}else{'failed'}) "backup=$bak"
            } else { Add-Row 'skill' "$name verify" '-' '-' 'failed' 'SKILL.md not found in release zip' }
          } else { Add-Row 'skill' "$name verify" '-' '-' 'failed' 'zip download failed' }
        } else { Add-Row 'skill' "$name verify" '-' '-' 'failed' "asset not found: $pattern" }
      }
      continue
    }

    # github-commit / github-subtree
    $upstreamAhead = ''
    if ($pin) {
      $latest = $pin.Substring(0, [Math]::Min(7, $pin.Length))
      $upHead = GhLatestCommit $repo
      if ($upHead -and $upHead -ne $pin -and -not $upHead.StartsWith($latest)) {
        $upstreamAhead = " upstream=$($upHead.Substring(0,[Math]::Min(7,$upHead.Length)))"
      }
    } else { $latest = GhLatestCommit $repo }
    $st = if (-not $latest) {'query-failed'} elseif ($local -eq $latest) {'current'} else {'outdated'}
    $sub = if ($src.PSObject.Properties['subtree']) { [string]$src.subtree } else { $null }
    $pinNote = if ($pin) { " (pinned$upstreamAhead)" } else { '' }
    Add-Row 'skill' $name $local $latest $st "commit $sub$pinNote"
    if ($st -eq 'outdated' -and -not $Check -and -not $DryRun) {
      if ($pin) {
        Add-Row 'skill' "$name verify" $local $latest 'manual' "pinned $latest; install this exact commit with the bash updater or manually"
        continue
      }
      if ($src.auto -and -not $sub) {
        # auto-detected upstream: probe common layouts inside the repo, fall back to manual
        $stageProbe = Join-Path $script:TMP_ROOT "dshu-probe-$name-$(Get-Random)"; Reg-JunkDir $stageProbe
        $probeSub = $null
        if (Git-CloneWithToken -Repo $repo -Stage $stageProbe) { $probeSub = Resolve-SkillSubtree -Stage $stageProbe -Name $name }
        if ($null -eq $probeSub) { Add-Row 'skill' "$name verify" '-' '-' 'manual' "auto-detected $repo; add subtree to skill-sources.json"; continue }
        $sub = $probeSub
      }
      $r=Update-SubtreeSkill -Dir $d.FullName -Name $name -Repo $repo -Subtree $sub -Keep $keep
      if ($r.ok) {
        $inst=Join-Path $d.FullName 'DSH-INSTALL.md'
        if(Test-Path $inst){
          $txt=Get-Content $inst -Raw -Encoding UTF8
          $txt=[regex]::Replace($txt,'克隆提交[：`\s]*[0-9a-f]{7,}','克隆提交：`'+$latest+'`',1)
          [IO.File]::WriteAllText($inst,$txt,[Text.UTF8Encoding]::new($false))
        }
        $now=LocalSkillVer -Dir $d.FullName -From $from
        Add-Row 'skill' "$name verify" $now $latest $(if($now -eq $latest){'updated'}else{'failed'}) "backup=$($r.bak)"
      } else { Add-Row 'skill' "$name verify" '-' '-' 'failed' $r.err }
    }
  }
}

# =====================================================================
# Main
# =====================================================================
Write-Host "DSH Universal Updater v3.0 | mode=$(if($Check){'check'}elseif($DryRun){'dry-run'}else{'update'}) | scope=$Scope | home=$script:DshHome" -ForegroundColor Cyan
if ($NoProxy) { Write-Host '  (proxy disabled)' -ForegroundColor DarkGray }
switch ($Scope) {
  'all'     { Check-Plugins; Check-Mcp; Check-Skills }
  'plugins' { Check-Plugins }
  'mcp'     { Check-Mcp }
  'skill'   { Check-Skills }
}
Write-Host "`n========== Summary ==========" -ForegroundColor Cyan
Print-Table

$bad = @($script:RESULTS | Where-Object { $_.Status -in @('failed','query-failed','error') })
$outdated = @($script:RESULTS | Where-Object { $_.Status -eq 'outdated' })
if ($Check) {
  Clear-RunJunk
  if ($outdated.Count -gt 0) {
    [Console]::Error.WriteLine("Check found $($outdated.Count) outdated: " + (($outdated | ForEach-Object { $_.Item }) -join ', '))
    exit 2
  }
}
if ($bad.Count -gt 0) {
  Clear-RunJunk   # keep registered backups on failure (temp/junk only)
  [Console]::Error.WriteLine("Failures: $($bad.Count)")
  $bad | ForEach-Object { [Console]::Error.WriteLine("  ! [$($_.Group)] $($_.Item): $($_.Status) $($_.Note)") }
  exit 1
}
Clear-RunJunk
Write-Host "`nDone. $(if($Check){'all current'}else{'updates verified'}). Skills hot-reload; binary/plugin changes require manual DSH restart." -ForegroundColor Green
exit 0
