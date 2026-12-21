#!/bin/bash
# dsh-all-update.sh — macOS/Linux native port of dsh-all-update.ps1 (no PowerShell).
# Uses: bash 3.2+, curl, jq, git, node, npm, tar, DSH-bundled pnpm.mjs.
# Usage:
#   dsh-all-update.sh                 # full update + re-read verification
#   dsh-all-update.sh --check         # read-only health check (exit 2 if outdated)
#   dsh-all-update.sh --dry-run       # query only, no writes
#   dsh-all-update.sh --scope plugins|mcp|skill|all
#   dsh-all-update.sh --only <name>   # match one item (substring)
#   dsh-all-update.sh --no-proxy      # ignore proxy env/config (default on this host)
#   dsh-all-update.sh --keep-backups  # keep this run's temp/backups
#   dsh-all-update.sh discover upstream|skills|plugins [options]
#                                     # find skill upstreams / new skills / new plugins (see dsh-discover.mjs --help)
# Never restarts DSH. Token is never printed.
set -o pipefail

UA='dsh-all-update/3.0-bash'
HERE="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${HOME:-$(printf '%s' "$USERPROFILE")}"
DSH_HOME="${DSH_HOME:-$HOME_DIR/.dsh}"
REG='https://registry.npmjs.org'
PROFILE_DIR=''
SKILLS_ROOT=''
SOURCES_JSON="$HERE/skill-sources.json"
TOOLS_JSON="$HERE/mcp-tools.json"
SCOPE='all'
CHECK=0; DRY=0; NO_PROXY=1; KEEP_BACKUPS=0; ONLY=''
DISCOVER=0; DISCOVER_ARGS=()

# ---------- args ----------
if [ "${1:-}" = "discover" ] || [ "${1:-}" = "--discover" ]; then
  DISCOVER=1
  shift
  DISCOVER_ARGS=("$@")
  set --
fi
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    --dry-run) DRY=1 ;;
    --no-proxy) NO_PROXY=1 ;;
    --use-proxy) NO_PROXY=0 ;;
    --keep-backups) KEEP_BACKUPS=1 ;;
    --scope) shift; [ $# -gt 0 ] && SCOPE="$1" ;;
    --only) shift; [ $# -gt 0 ] && ONLY="$1" ;;
    --profile-dir) shift; [ $# -gt 0 ] && PROFILE_DIR="$1" ;;
    --skills-root) shift; [ $# -gt 0 ] && SKILLS_ROOT="$1" ;;
    --config) shift; [ $# -gt 0 ] && CONFIG_FILE="$1" ;;
    --tools-file) shift; [ $# -gt 0 ] && TOOLS_JSON="$1" ;;
  esac
  shift
done

# ---------- config ----------
CONFIG_FILE="${CONFIG_FILE:-$HERE/config.json}"
if [ ! -f "$TOOLS_JSON" ] && [ -f "$HERE/mcp-tools.local.json" ]; then
  TOOLS_JSON="$HERE/mcp-tools.local.json"
fi
cfg() { # cfg key default
  local v=''
  if [ -f "$CONFIG_FILE" ]; then
    v=$(jq -r --arg k "$1" '.[$k] // empty' "$CONFIG_FILE" 2>/dev/null)
  fi
  [ -n "$v" ] && printf '%s' "$v" || printf '%s' "$2"
}
expand() { printf '%s' "$1" | sed -e "s|\${DSH_HOME}|$DSH_HOME|g" -e "s|\${HOME}|$HOME_DIR|g" -e "s|\${USERPROFILE}|$HOME_DIR|g"; }

REG=$(cfg npmRegistry "$REG")
CONF_PROXY=$(expand "$(cfg proxy '')")
PROFILE_DIR="${PROFILE_DIR:-$(expand "$(cfg profileDir "${DSH_HOME}/profiles/desktop")")}"
SKILLS_ROOT="${SKILLS_ROOT:-$(expand "$(cfg skillsRoot "${DSH_HOME}/skills")")}"
BACKUP_ROOT=$(expand "$(cfg backupRoot "${DSH_HOME}/skills-manager/backups")")
PNPM_MJS=$(expand "$(cfg pnpmMjs '/Applications/DeepSeek Harness.app/Contents/Resources/runtime/primary-runtime/dependencies/pnpm/bin/pnpm.mjs')")
NODE_BIN=$(cfg nodeBin "$(command -v node)")
NPM_CLI=$(cfg npmCli '')
[ -z "$NODE_BIN" ] && NODE_BIN="$(command -v node)"

if [ "$DISCOVER" = 1 ]; then
  exec "$NODE_BIN" "$HERE/dsh-discover.mjs" "--config" "$CONFIG_FILE" "--dsh-home" "$DSH_HOME" "--profile-dir" "$PROFILE_DIR" "--skills-root" "$SKILLS_ROOT" "${DISCOVER_ARGS[@]}"
fi

# token: env > file > gh keyring (never echoed)
TOKEN="${GH_TOKEN:-}"
if [ -z "$TOKEN" ] && [ -r "$DSH_HOME/secrets/github.token" ]; then TOKEN=$(tr -d '\r\n' < "$DSH_HOME/secrets/github.token"); fi
if [ -z "$TOKEN" ] && command -v gh >/dev/null 2>&1; then TOKEN=$(gh auth token 2>/dev/null); fi

# proxy: this host has no working proxy; force direct unless explicitly asked
CURL_ARGS=(-sS --max-time 25 -H "User-Agent: $UA")
if [ "$NO_PROXY" = 1 ]; then CURL_ARGS+=(--noproxy '*'); fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dshu.XXXXXX")
# merge per-machine skill source overrides (config.skillSources) over the repo table
if [ -f "$CONFIG_FILE" ] && [ -f "$SOURCES_JSON" ] && jq -e '.skillSources | length > 0' "$CONFIG_FILE" >/dev/null 2>&1; then
  if jq -s '.[0] * {entries: ((.[0].entries // {}) + (.[1].skillSources // {}))}' "$SOURCES_JSON" "$CONFIG_FILE" > "$TMP_ROOT/sources.json" 2>/dev/null; then
    SOURCES_JSON="$TMP_ROOT/sources.json"
  fi
fi
REV_DIR="$HOME_DIR/.skill-store/.upstream-revs"
RESULTS="$TMP_ROOT/results.tsv"
: > "$RESULTS"
JUNK_DIRS="$TMP_ROOT/junkdirs"; JUNK_FILES="$TMP_ROOT/junkfiles"; : > "$JUNK_DIRS"; : > "$JUNK_FILES"
reg_dir() { printf '%s\n' "$1" >> "$JUNK_DIRS"; }
reg_file() { printf '%s\n' "$1" >> "$JUNK_FILES"; }
cleanup() {
  [ "$KEEP_BACKUPS" = 1 ] && { echo "  (keeping temp/backups: --keep-backups)"; return; }
  local dc=0 fc=0 d f
  while IFS= read -r d; do [ -n "$d" ] && [ -e "$d" ] && { rm -rf "$d" && dc=$((dc+1)); }; done < "$JUNK_DIRS"
  while IFS= read -r f; do [ -n "$f" ] && [ -e "$f" ] && { rm -f "$f" && fc=$((fc+1)); }; done < "$JUNK_FILES"
  rm -rf "$TMP_ROOT"
  [ $dc -gt 0 ] || [ $fc -gt 0 ] && echo "  cleaned temp: $dc dirs, $fc files"
}

add_row() { # group item local latest status note
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$RESULTS"
  printf '  [%-16s] %-28s %-12s -> %-12s %s\n' "$1" "$2" "${3:--}" "${4:--}" "$5"
}
print_table() {
  echo; printf '%-9s %-30s %-12s %-12s %-12s %s\n' GROUP ITEM LOCAL LATEST STATUS NOTE
  awk -F'\t' '{printf "%-9s %-30s %-12s %-12s %-12s %s\n",$1,$2,$3,$4,$5,$6}' "$RESULTS"
}

curl_json() { # url auth
  local a=("${CURL_ARGS[@]}")
  [ "$2" = 1 ] && [ -n "$TOKEN" ] && a+=(-H "Authorization: Bearer $TOKEN")
  curl "${a[@]}" "$1" 2>/dev/null
}
curl_dl() { # url out [timeout]
  local a=(-sS -L --max-time "${3:-120}" -H "User-Agent: $UA")
  [ "$NO_PROXY" = 1 ] && a+=(--noproxy '*')
  curl "${a[@]}" -o "$2" "$1" >/dev/null 2>&1
}
npm_latest() { curl_json "$REG/$1/latest" 0 | jq -r '.version // empty' 2>/dev/null; }
local_npm_ver() { [ -f "$1/package.json" ] && jq -r '.version // empty' "$1/package.json" 2>/dev/null || true; }
gh_latest_tag() { curl_json "https://api.github.com/repos/$1/releases/latest" 1 | jq -r '.tag_name // empty' 2>/dev/null; }
gh_latest_commit() { curl_json "https://api.github.com/repos/$1/commits?per_page=1" 1 | jq -r '.[0].sha // empty' 2>/dev/null | cut -c1-7; }
gh_asset() { # repo pattern -> "url<TAB>name" ; pattern is a bash glob
  local repo="$1" pat="$2" name url found=''
  while IFS=$'\t' read -r url name; do
    [ -z "$name" ] && continue
    if [[ "$name" == $pat ]]; then printf '%s\t%s\n' "$url" "$name"; return; fi
  done < <(curl_json "https://api.github.com/repos/$repo/releases/latest" 1 | jq -r '.assets[]? | "\(.browser_download_url)\t\(.name)"' 2>/dev/null)
}
field_ver() { # file regex -> captured group 1
  [ -f "$1" ] || return 0
  grep -Eo "$2" "$1" 2>/dev/null | head -1 | sed -E 's/.*\(//; s/\)$//' || true
}
local_skill_ver() { # dir from
  local from="$2" d="$1" v=''
  case "$from" in
    SKILL.md:*)
      local key="${from#SKILL.md:}"
      [ -f "$d/SKILL.md" ] && v=$(grep -Eim1 "^${key}:[[:space:]]*['\"]?[0-9]+\.[0-9]+\.[0-9]+" "$d/SKILL.md" 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.+-]*' | head -1)
      printf '%s' "$v" ;;
    commit|DSH-INSTALL.md:commit)
      # prefer the tracked upstream revision (full or 7-char), then install-doc markers
      local nm; nm=$(basename "$d")
      if [ -f "$REV_DIR/$nm" ]; then v=$(cut -c1-7 "$REV_DIR/$nm" | head -1); fi
      if [ -z "$v" ]; then
        for f in DSH-INSTALL.md INSTALL-DSH.md SKILL.md; do
          [ -f "$d/$f" ] || continue
          v=$(grep -Eio '(clone commit|克隆提交|commit)[：`[:space:]]*[0-9a-f]{7,}' "$d/$f" 2>/dev/null | grep -Eo '[0-9a-f]{7}' | head -1)
          [ -n "$v" ] && break
        done
      fi
      printf '%s' "$v" ;;
    *) printf '' ;;
  esac
}
pnpm_add() { # workdir specs...
  local wd="$1"; shift
  if [ -f "$PNPM_MJS" ]; then
    ( cd "$wd" && ELECTRON_RUN_AS_NODE=1 "$NODE_BIN" "$PNPM_MJS" add "$@" --registry "$REG" ) >>"$TMP_ROOT/pnpm.log" 2>&1
    return $?
  fi
  if command -v pnpm >/dev/null 2>&1; then
    ( cd "$wd" && pnpm add "$@" --registry "$REG" ) >>"$TMP_ROOT/pnpm.log" 2>&1
    return $?
  fi
  return 1
}
skip_item() { # kind name -> 0 if configured to skip
  local kind="$1" name="$2"
  [ -f "$CONFIG_FILE" ] || return 1
  jq -e --arg k "$kind" --arg n "$name" '.skip[$k] // [] | index($n) != null' "$CONFIG_FILE" >/dev/null 2>&1
}
npm_global() { # pkg@ver [prefix]
  local spec="$1" prefix="$2"
  if [ -n "$NPM_CLI" ] && [ -f "$NPM_CLI" ]; then
    "$NODE_BIN" "$NPM_CLI" install -g "$spec" ${prefix:+--prefix "$prefix"} --registry="$REG" --no-audit --no-fund >>"$TMP_ROOT/npm.log" 2>&1
  else
    npm install -g "$spec" ${prefix:+--prefix "$prefix"} --registry="$REG" --no-audit --no-fund >>"$TMP_ROOT/npm.log" 2>&1
  fi
}

# ---------- skill source config helpers (jq) ----------
src_field() { jq -r --arg n "$1" --arg f "$2" '.entries[$n][$f] // empty' "$SOURCES_JSON" 2>/dev/null; }
src_has() { jq -e --arg n "$1" --arg f "$2" '.entries[$n] | has($f)' "$SOURCES_JSON" >/dev/null 2>&1; }
src_keep() { jq -r --arg n "$1" '.entries[$n].keep[]? // empty' "$SOURCES_JSON" 2>/dev/null; }

detect_skill_source() { # dir name -> repo or empty (explicit metadata only, never SKILL.md body)
  local dir="$1" name="$2" f repo=''
  for f in DSH-INSTALL.md INSTALL-DSH.md; do
    [ -f "$dir/$f" ] || continue
    repo=$(grep -Eio 'github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+' "$dir/$f" 2>/dev/null | head -1 | sed -E 's#.*[Gg]it[Hh]ub\.com/##')
    [ -z "$repo" ] && repo=$(grep -Eim1 '^(upstream|repo|repository|source)[：:]?[[:space:]]*[A-Za-z0-9._-]+/[A-Za-z0-9._-]+' "$dir/$f" 2>/dev/null | grep -Eo '[A-Za-z0-9._-]+/[A-Za-z0-9._-]+' | head -1)
    [ -n "$repo" ] && break
  done
  if [ -z "$repo" ] && [ -f "$dir/SKILL.md" ]; then
    # only the YAML frontmatter block; body links are docs references, not the source repo
    local fm
    fm=$(awk 'NR==1&&/^---/{f=1;next} f&&/^---/{exit} f' "$dir/SKILL.md" 2>/dev/null \
      | grep -Eim1 '^(source|repo|repository|upstream|homepage)[[:space:]]*:' \
      | awk '{sub(/^[^:]+:[[:space:]]*/, ""); gsub(/["\047]/, ""); sub(/^https?:\/\/github\.com\//, ""); sub(/^git@github\.com:/, ""); sub(/^github\.com\//, ""); sub(/\.git$/, ""); sub(/\/$/, ""); print; exit}' 2>/dev/null)
    if printf '%s' "$fm" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'; then repo="$fm"; fi
  fi
  printf '%s' "$repo"
}

clone_repo() { # repo stage [ref] -> 0/1 ; codeload tarball, top-level "<repo>-<ref>/" stripped
  local repo="$1" stage="$2" ref="${3:-}" url="https://codeload.github.com/$repo/tar.gz/refs/heads/main"
  [ -n "$ref" ] && url="https://codeload.github.com/$repo/tar.gz/$ref"
  mkdir -p "$stage"
  if ! curl_dl "$url" "$stage/src.tgz" 120; then
    [ -n "$ref" ] && return 1
    url="https://codeload.github.com/$repo/tar.gz/HEAD"
    curl_dl "$url" "$stage/src.tgz" 120 || return 1
  fi
  tar -xzf "$stage/src.tgz" -C "$stage" --strip-components=1 2>/dev/null || return 1
  rm -f "$stage/src.tgz"
  return 0
}
resolve_subtree() { # stage name -> subtree (relative) or __NONE__
  local stage="$1" name="$2" c
  for c in "skills/$name" ".claude/skills/$name" "$name" ''; do
    local p="$stage/$c"; [ -z "$c" ] && p="$stage"
    [ -f "$p/SKILL.md" ] && { printf '%s' "$c"; return; }
  done
  # fallback: any immediate directory holding SKILL.md (frontmatter name match)
  local cand; cand=$(find "$stage" -maxdepth 3 -name SKILL.md -type f 2>/dev/null | head -5)
  while IFS= read -r one; do
    [ -z "$one" ] && continue
    if grep -Eqim1 "^name:[[:space:]]*['\"]?$name['\"]?[[:space:]]*$" "$one" 2>/dev/null; then
      local rel="${one#$stage/}"; printf '%s' "${rel%/SKILL.md}"; return
    fi
  done <<EOF
$cand
EOF
  printf '__NONE__'
}
backup_skill() { # dir name -> backup path
  local dir="$1" name="$2" stamp; stamp=$(date +%Y%m%d-%H%M%S)
  local dest="$BACKUP_ROOT/dsh-all-update-$stamp/$name"
  mkdir -p "$dest"; cp -a "$dir/." "$dest/" 2>/dev/null
  printf '%s' "$dest"
}
copy_skill_content() { # src dst keepfile
  local src="$1" dst="$2" keepfile="$3"
  local ktmp; ktmp=$(mktemp -d "$TMP_ROOT/keep.XXXXXX")
  # follow a skill symlink (~/.dsh/skills/x -> ~/.skill-store/...); find won't descend a symlink
  local rdst; rdst=$(cd "$dst" 2>/dev/null && pwd -P) || rdst="$dst"
  while IFS= read -r k; do
    [ -z "$k" ] && continue
    [ -e "$rdst/$k" ] && cp -a "$rdst/$k" "$ktmp/" 2>/dev/null
  done < "$keepfile"
  find "$rdst" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null
  cp -a "$src/." "$rdst/" 2>/dev/null
  while IFS= read -r k; do
    [ -z "$k" ] && continue
    [ -e "$ktmp/$(basename "$k")" ] && cp -a "$ktmp/$(basename "$k")" "$rdst/$k" 2>/dev/null
  done < "$keepfile"
  rm -rf "$ktmp"
}
update_subtree_skill() { # dir name repo subtree keepfile [ref]
  local dir="$1" name="$2" repo="$3" sub="$4" keepfile="$5" ref="${6:-}"
  local stage="$TMP_ROOT/stage-$name-$$"; reg_dir "$stage"
  clone_repo "$repo" "$stage" "$ref" || { printf 'clone failed'; return 1; }
  local src="$stage"; [ -n "$sub" ] && src="$stage/$sub"
  [ -f "$src/SKILL.md" ] || { printf 'subtree missing: %s' "$sub"; return 1; }
  local bak; bak=$(backup_skill "$dir" "$name")
  copy_skill_content "$src" "$dir" "$keepfile"
  printf '%s' "$bak"
  return 0
}

# =====================================================================
check_plugins() {
  echo; echo "=== A. Plugins / marketplace (profile: $PROFILE_DIR) ==="
  local pj="$PROFILE_DIR/package.json"
  if [ ! -f "$pj" ]; then add_row plugin profile - - error 'package.json not found'; return; fi
  local deps="$TMP_ROOT/deps.$$"; : > "$deps"
  jq -r '.dependencies // {} | to_entries[] | "\(.key)\t\(.value)"' "$pj" >> "$deps" 2>/dev/null
  jq -r '.optionalDependencies // {} | to_entries[] | "\(.key)\t\(.value)"' "$pj" >> "$deps" 2>/dev/null
  jq -r '.devDependencies // {} | to_entries[] | "\(.key)\t\(.value)"' "$pj" >> "$deps" 2>/dev/null
  sort -u "$deps" -o "$deps"
  [ -s "$deps" ] || { add_row plugin profile - - error 'no dependencies'; return; }
  local name spec latest localver st repo tag localtag asset
  while IFS=$'\t' read -r name spec; do
    [ -z "$name" ] && continue
    [ -n "$ONLY" ] && [[ "$name" != *"$ONLY"* ]] && continue
    if skip_item plugins "$name"; then add_row plugin "$name" "$spec" - custom 'config skip (pinned channel/unstable latest)'; continue; fi
    case "$spec" in file:*|link:*|workspace:*|npm:*|git+*|git@*) add_row plugin "$name" "$spec" - skipped 'local/alias spec'; continue ;; esac
    case "$spec" in
      http://*|https://*)
        repo=''; [[ "$spec" =~ github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/releases ]] && repo="${BASH_REMATCH[1]}"
        tag=$([ -n "$repo" ] && gh_latest_tag "$repo")
        localtag=''; [[ "$spec" =~ /(v?[0-9]+\.[0-9]+\.[0-9]+[^/]*)/ ]] && localtag="${BASH_REMATCH[1]}"
        if [ -z "$tag" ]; then st=query-failed
        elif [ "$localtag" = "$tag" ] || [[ "$spec" == *"$tag"* ]]; then st=current
        else st=outdated; fi
        add_row plugin "$name" "${localtag:--}" "${tag:--}" "$st" 'GitHub tarball'
        if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
          asset=$(gh_asset "$repo" '*.tgz' | cut -f1)
          if [ -n "$asset" ]; then
            if pnpm_add "$PROFILE_DIR" "$asset"; then add_row plugin "$name verify" "$localtag" "$tag" updated 'pnpm tarball'
            else add_row plugin "$name verify" - - failed 'pnpm add failed'; fi
          else add_row plugin "$name verify" - - failed 'no .tgz asset'; fi
        fi ;;
      *)
        localver=$(printf '%s' "$spec" | sed -E 's/^[\^~>=< ]+//')
        latest=$(npm_latest "$name")
        if [ -z "$latest" ]; then st=query-failed
        elif [ "$localver" = "$latest" ]; then st=current
        else st=outdated; fi
        add_row plugin "$name" "${localver:--}" "${latest:--}" "$st"
        if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
          if pnpm_add "$PROFILE_DIR" "$name@$latest"; then
            now=$(jq -r --arg n "$name" '(.dependencies // {})[$n] // (.optionalDependencies // {})[$n] // (.devDependencies // {})[$n] // empty' "$pj" 2>/dev/null | sed -E 's/^[\^~>=< ]+//')
            [ "$now" = "$latest" ] && add_row plugin "$name verify" "$now" "$latest" updated 'pnpm + reread' \
              || add_row plugin "$name verify" "$now" "$latest" failed "reread=$now"
          else add_row plugin "$name verify" - - failed 'pnpm add failed'; fi
        fi ;;
    esac
  done < "$deps"
}

check_mcp() {
  echo; echo "=== B. MCP / CLI tools ==="
  [ -f "$TOOLS_JSON" ] || { add_row mcp manifest - - skipped 'mcp-tools.json not found'; return; }
  local cnt; cnt=$(jq '.entries | length' "$TOOLS_JSON" 2>/dev/null || echo 0)
  if [ "$cnt" = 0 ]; then add_row mcp manifest 0 - skipped 'no entries; add tools to mcp-tools.json'; return; fi
  local name kind localpath local latest st spec prefix repo asset bin dl zip ext found now
  while IFS= read -r idx; do
    name=$(jq -r ".entries[$idx].name // empty" "$TOOLS_JSON")
    [ -n "$ONLY" ] && [[ "$name" != *"$ONLY"* ]] && continue
    kind=$(jq -r ".entries[$idx].kind // empty" "$TOOLS_JSON")
    localpath=$(expand "$(jq -r ".entries[$idx].local // empty" "$TOOLS_JSON")")
    [ -n "$localpath" ] && [ ! -e "$localpath" ] && { localpath=$(command -v "$(basename "$localpath")" 2>/dev/null || echo "$localpath"); }
    local=''; latest=''
    case "$kind" in
      npm) local=$(local_npm_ver "$localpath"); latest=$(npm_latest "$(jq -r ".entries[$idx].pkg" "$TOOLS_JSON")") ;;
      config) local=$(grep -Eo '"version"[[:space:]]*:[[:space:]]*"[^"]+"' "$localpath" 2>/dev/null | head -1 | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+'); latest=$(gh_latest_tag "$(jq -r ".entries[$idx].repo" "$TOOLS_JSON")" | sed 's/^v//') ;;
      binary) [ -x "$localpath" ] && local=$("$localpath" --version 2>/dev/null | head -1 | sed -E 's/^[a-z-]+[[:space:]]*//I'); latest=$(gh_latest_tag "$(jq -r ".entries[$idx].repo" "$TOOLS_JSON")" | sed 's/^v//') ;;
      *) add_row mcp "$name" - - skipped "unknown kind=$kind"; continue ;;
    esac
    if [ -z "$latest" ]; then st=query-failed; elif [ "$local" = "$latest" ]; then st=current; else st=outdated; fi
    add_row mcp "$name" "${local:--}" "${latest:--}" "$st"
    if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
      if [ "$kind" = npm ]; then
        spec="$(jq -r ".entries[$idx].pkg" "$TOOLS_JSON")@$latest"; prefix=$(expand "$(jq -r ".entries[$idx].prefix // empty" "$TOOLS_JSON")")
        npm_global "$spec" "$prefix"; now=$(local_npm_ver "$localpath")
        [ "$now" = "$latest" ] && add_row mcp "$name verify" "$now" "$latest" updated \
          || add_row mcp "$name verify" "$now" "$latest" failed 'npm install + reread'
      elif [ "$kind" = binary ] && [ -n "$(jq -r ".entries[$idx].asset // empty" "$TOOLS_JSON")" ]; then
        assetpat=$(jq -r ".entries[$idx].asset // empty" "$TOOLS_JSON")
        asset_url=$(gh_asset "$(jq -r ".entries[$idx].repo" "$TOOLS_JSON")" "$assetpat" | cut -f1)
        if [ -n "$asset_url" ]; then
          binext="$TMP_ROOT/bin-$name-$$"; reg_dir "$binext"; mkdir -p "$binext"
          dlfile="$TMP_ROOT/$name-$latest.asset"; reg_file "$dlfile"
          if curl_dl "$asset_url" "$dlfile" 240; then
            case "$assetpat" in
              *.tar.gz|*.tgz) tar -xzf "$dlfile" -C "$binext" 2>/dev/null ;;
              *.zip) unzip -qo "$dlfile" -d "$binext" 2>/dev/null ;;
              *) cp "$dlfile" "$binext/asset.bin" 2>/dev/null ;;
            esac
            binname=$(jq -r ".entries[$idx].binname // empty" "$TOOLS_JSON"); [ -z "$binname" ] && binname=$(basename "$localpath")
            binpath=$(find "$binext" -type f -name "$binname" 2>/dev/null | head -1)
            if [ -n "$binpath" ]; then
              bakbin="${localpath}.bak-$(date +%Y%m%d-%H%M%S)"; newbin="${localpath}.new.$$"
              cp -a "$localpath" "$bakbin" 2>/dev/null
              if cp "$binpath" "$newbin" && chmod +x "$newbin" && mv -f "$newbin" "$localpath"; then
                now=$( "$localpath" --version 2>/dev/null | head -1 | sed -E 's/^[a-z-]+[[:space:]]*//I' )
                [ "$now" = "$latest" ] && add_row mcp "$name verify" "$now" "$latest" updated "release asset; backup=$bakbin" \
                  || add_row mcp "$name verify" "${now:--}" "$latest" failed "reread; backup=$bakbin"
              else
                add_row mcp "$name verify" - - failed "binary install failed; backup=$bakbin"
              fi
            else
              add_row mcp "$name verify" - - failed "binary not found in asset: $binname"
            fi
          else
            add_row mcp "$name verify" - - failed "asset download failed: $assetpat"
          fi
        else
          add_row mcp "$name verify" - - failed "asset not found: $assetpat"
        fi
      else add_row mcp "$name verify" - - skipped 'config/binary tool needs manual update'; fi
    fi
  done < <(seq 0 $((cnt-1)))
}

check_skills() {
  echo; echo "=== C. Skills (scanning $SKILLS_ROOT) ==="
  [ -d "$SKILLS_ROOT" ] || { add_row skill skillsRoot - - error 'directory not found'; return; }
  local d name strategy repo from local latest st keepfile sub bak now pin
  keepfile="$TMP_ROOT/keep.$$"; : > "$keepfile"
  for d in "$SKILLS_ROOT"/*; do
    [ -d "$d" ] || continue
    name=$(basename "$d")
    [ -n "$ONLY" ] && [[ "$name" != *"$ONLY"* ]] && continue
    : > "$keepfile"
    pin=''
    if [ -f "$SOURCES_JSON" ] && jq -e --arg n "$name" '.entries[$n] != null' "$SOURCES_JSON" >/dev/null 2>&1; then
      strategy=$(src_field "$name" strategy); strategy=${strategy:-github-subtree}
      repo=$(src_field "$name" repo); from=$(src_field "$name" version_from); from=${from:-commit}
      pin=$(src_field "$name" pin)
      src_keep "$name" > "$keepfile"
    else
      repo=$(detect_skill_source "$d" "$name")
      [ -z "$repo" ] && { add_row skill "$name" - - skipped 'no upstream metadata'; continue; }
      strategy=github-subtree; from=commit
    fi
    case "$strategy" in
      skip) add_row skill "$name" - - custom "$(src_field "$name" note 2>/dev/null || echo 'config skip')"; continue ;;
      special) add_row skill "$name" - - skipped 'special: self-managed'; continue ;;
    esac
    local=$(local_skill_ver "$d" "$from")
    case "$strategy" in
      npm-skill)
        local pkg; pkg=$(src_field "$name" pkg); latest=$(npm_latest "$pkg")
        if [ -z "$latest" ]; then st=query-failed; elif [ "$local" = "$latest" ]; then st=current; else st=outdated; fi
        add_row skill "$name" "${local:--}" "${latest:--}" "$st" "npm $pkg"
        if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
          local tarball stage zip root bakfile
          tarball=$(curl_json "$REG/$pkg/latest" 0 | jq -r '.dist.tarball // empty' 2>/dev/null)
          if [ -n "$tarball" ]; then
            stage="$TMP_ROOT/npm-$name-$$"; zip="$TMP_ROOT/$name-$$.tgz"
            mkdir -p "$stage"; reg_dir "$stage"; reg_file "$zip"
            curl_dl "$tarball" "$zip" 120 && tar -xzf "$zip" -C "$stage" 2>/dev/null
            root="$stage/package"; [ -f "$root/SKILL.md" ] || root="$stage"
            bakfile=$(backup_skill "$d" "$name"); copy_skill_content "$root" "$d" "$keepfile"
            now=$(local_skill_ver "$d" "$from")
            [ "$now" = "$latest" ] && add_row skill "$name verify" "$now" "$latest" updated "backup=$bakfile" \
              || add_row skill "$name verify" "$now" "$latest" failed "backup=$bakfile"
          else add_row skill "$name verify" - - failed 'npm tarball fetch failed'; fi
        fi ;;
      github-release)
        local tag pattern asset zip ext root bakfile
        tag=$(gh_latest_tag "$repo"); latest=$(printf '%s' "$tag" | sed 's/^v//')
        if [ -z "$tag" ]; then st=query-failed; elif [ "$local" = "$latest" ]; then st=current; else st=outdated; fi
        add_row skill "$name" "${local:--}" "${latest:--}" "$st" "release $tag"
        if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
          pattern=$(src_field "$name" asset_pattern); [ -n "$pattern" ] && pattern=${pattern//\{version\}/$latest} || pattern="*$latest*.zip"
          asset=$(gh_asset "$repo" "$pattern" | cut -f1)
          if [ -n "$asset" ]; then
            zip="$TMP_ROOT/$name-$$.zip"; reg_file "$zip"; curl_dl "$asset" "$zip" 120
            if [ -s "$zip" ]; then
              ext="$TMP_ROOT/ext-$name-$$"; reg_dir "$ext"; mkdir -p "$ext"; unzip -qo "$zip" -d "$ext" 2>/dev/null || tar -xzf "$zip" -C "$ext" 2>/dev/null
              root="$ext"; for i in 1 2 3 4 5; do [ -f "$root/SKILL.md" ] && break; c=$(find "$root" -mindepth 1 -maxdepth 1 -type d | head -1); [ -z "$c" ] && break; root="$c"; done
              if [ -f "$root/SKILL.md" ]; then
                bakfile=$(backup_skill "$d" "$name"); copy_skill_content "$root" "$d" "$keepfile"
                now=$(local_skill_ver "$d" "$from")
                [ "$now" = "$latest" ] && add_row skill "$name verify" "$now" "$latest" updated "backup=$bakfile" \
                  || add_row skill "$name verify" "$now" "$latest" failed "backup=$bakfile"
              else add_row skill "$name verify" - - failed 'SKILL.md not found in release'; fi
            else add_row skill "$name verify" - - failed 'zip download failed'; fi
          else add_row skill "$name verify" - - failed "asset not found: $pattern"; fi
        fi ;;
      *) # github-commit / github-subtree
        upstream_ahead=""
        if [ -n "$pin" ]; then
          latest=$(printf '%s' "$pin" | cut -c1-7)
          up_head=$(gh_latest_commit "$repo")
          if [ -n "$up_head" ] && [ "$up_head" != "$pin" ] && [ "${up_head:0:${#latest}}" != "$latest" ]; then
            upstream_ahead=" upstream=${up_head:0:7}"
          fi
        else latest=$(gh_latest_commit "$repo"); fi
        if [ -z "$latest" ]; then st=query-failed; elif [ "$local" = "$latest" ]; then st=current; else st=outdated; fi
        sub=$(src_field "$name" subtree)
        note="commit ${sub:-auto}"; [ -n "$pin" ] && note="$note (pinned${upstream_ahead})"
        add_row skill "$name" "${local:--}" "${latest:--}" "$st" "$note"
        if [ "$st" = outdated ] && [ $CHECK = 0 ] && [ $DRY = 0 ]; then
          if [ -f "$SOURCES_JSON" ] && [ "$(jq -r --arg n "$name" 'if (.entries[$n].auto // false) then 1 else 0 end' "$SOURCES_JSON")" = 1 ] && [ -z "$sub" ]; then
            local probe="$TMP_ROOT/probe-$name-$$"; reg_dir "$probe"
            clone_repo "$repo" "$probe" "$pin" && sub=$(resolve_subtree "$probe" "$name")
            [ "$sub" = __NONE__ ] && { add_row skill "$name verify" - - manual "auto-detected $repo; add subtree"; continue; }
          fi
          bak=$(update_subtree_skill "$d" "$name" "$repo" "$sub" "$keepfile" "$pin") && rc=0 || rc=1
          if [ $rc = 0 ]; then
            mkdir -p "$REV_DIR"; printf '%s\n' "$latest" > "$REV_DIR/$name"
            if [ -f "$d/DSH-INSTALL.md" ]; then
              sed -i '' -E "s/(克隆提交|\`commit\`|\`克隆提交\`)[：:][[:space:]]*\`?[0-9a-f]{7,}\`?/\1：\`$latest\`/I" "$d/DSH-INSTALL.md" 2>/dev/null || true
            fi
            now=$(local_skill_ver "$d" "$from")
            [ "$now" = "$latest" ] && add_row skill "$name verify" "$now" "$latest" updated "backup=$bak" \
              || add_row skill "$name verify" "$now" "$latest" failed "backup=$bak"
          else add_row skill "$name verify" - - failed "$bak"; fi
        fi ;;
    esac
  done
}

# =====================================================================
mode=update; [ $CHECK = 1 ] && mode=check; [ $DRY = 1 ] && mode=dry-run
echo "DSH Universal Updater (bash) | mode=$mode | scope=$SCOPE | home=$DSH_HOME"
[ $NO_PROXY = 1 ] && echo "  (proxy disabled: direct)"
case "$SCOPE" in
  all) check_plugins; check_mcp; check_skills ;;
  plugins) check_plugins ;;
  mcp) check_mcp ;;
  skill) check_skills ;;
esac
echo; echo "========== Summary =========="
print_table

bad=$(awk -F'\t' '$5=="failed"||$5=="query-failed"||$5=="error"{n++}END{print n+0}' "$RESULTS")
outdated=$(awk -F'\t' '$5=="outdated"{n++}END{print n+0}' "$RESULTS")
outdated_list=$(awk -F'\t' '$5=="outdated"{printf "%s ",$2}' "$RESULTS")
bad_detail=$(awk -F'\t' '$5=="failed"||$5=="query-failed"||$5=="error"{printf "  ! [%s] %s: %s %s\n",$1,$2,$5,$6}' "$RESULTS")
if [ $CHECK = 1 ]; then
  if [ "$outdated" -gt 0 ]; then
    cleanup
    echo "Check found $outdated outdated: $outdated_list" >&2
    exit 2
  fi
  if [ "$bad" -gt 0 ]; then
    cleanup
    echo "Failures: $bad" >&2
    printf '%s\n' "$bad_detail" >&2
    exit 1
  fi
  cleanup
  echo "Done. all current."
  exit 0
fi
if [ "$bad" -gt 0 ]; then
  cleanup
  echo "Failures: $bad" >&2
  printf '%s\n' "$bad_detail" >&2
  exit 1
fi
cleanup
echo "Done. updates verified. Skills hot-reload; plugin changes need DSH restart."
exit 0
