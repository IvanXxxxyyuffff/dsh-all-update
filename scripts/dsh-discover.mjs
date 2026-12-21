#!/usr/bin/env node
// dsh-discover.mjs — discovery helpers for the DSH Universal Updater.
// Built-ins only (Node 18+). Never prints tokens; never modifies memory/skills.
//
// Subcommands:
//   upstream   probe local skills that have no upstream mapping.
//              - exact-name lookup via skills.sh, optional content comparison
//              - optional GitHub code-search fallback (--deep)
//              - optional --apply writes high-confidence mappings to config.json
//   skills     search new installable skills via skills.sh (--query <term>)
//   plugins    list installable plugins from the public DSH plugin catalog
//              (not currently installed in the profile)
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';

const HERE = path.dirname(fileURLToPath(import.meta.url));

// Node 24+ proxy passthrough: built-in fetch (undici) only honors HTTPS_PROXY/
// HTTP_PROXY when NODE_USE_ENV_PROXY=1. Re-exec once with that flag when a proxy
// is configured; the marker prevents an infinite loop. Older Node: no-op — the
// user can opt in manually with NODE_USE_ENV_PROXY=1 or node --use-env-proxy.
if (!process.env.DSH_DISCOVER_PROXY_REEXEC &&
    (process.env.HTTPS_PROXY || process.env.https_proxy || process.env.HTTP_PROXY || process.env.http_proxy)) {
  const major = Number(process.versions.node.split('.')[0]);
  if (major >= 24) {
    const env = { ...process.env, NODE_USE_ENV_PROXY: '1', DSH_DISCOVER_PROXY_REEXEC: '1' };
    const r = spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...process.argv.slice(2)],
      { stdio: 'inherit', env });
    process.exit(r.status == null ? 1 : r.status);
  }
}

const UA = 'dsh-discover/1.0';
const SKILLS_SH = 'https://skills.sh';
const CATALOG_URL = 'https://cdn.jsdelivr.net/npm/dsh-plugin-catalog/index.json';

function parseArgs(argv) {
  const opts = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      let key = a.slice(2);
      let val;
      if (key.includes('=')) [key, val] = key.split('=', 2);
      if (['json', 'deep', 'apply', 'refresh', 'help', 'include-mapped'].includes(key)) {
        opts[key] = val === undefined ? true : val !== 'false';
      } else {
        if (val === undefined && i + 1 < argv.length && !argv[i + 1].startsWith('--')) val = argv[++i];
        opts[key] = val === undefined ? true : val;
      }
    } else {
      opts._.push(a);
    }
  }
  return opts;
}

const opts = parseArgs(process.argv.slice(2));
const cmd = opts._[0] || (opts.help ? 'help' : '');
if (!cmd || cmd === 'help' || opts.help) {
  printHelp();
  process.exit(cmd ? 0 : 2);
}

function printHelp() {
  console.log(`dsh-discover — DSH skill/plugin discovery

Usage:
  node scripts/dsh-discover.mjs upstream [--limit 25] [--skill NAME]
         [--deep] [--deep-limit 5] [--min-similarity 0.55] [--apply]
         [--json] [--out FILE] [--include-mapped]
  node scripts/dsh-discover.mjs skills --query <关键词> [--limit 20] [--json]
  node scripts/dsh-discover.mjs plugins [--query <关键词>] [--limit 30]
         [--category <cat>] [--refresh] [--json]

Shared options:
  --config <file> --dsh-home <dir> --profile-dir <dir> --skills-root <dir>
`);
}

// ---------- config ----------
const dshHome = path.resolve(String(opts['dsh-home'] || process.env.DSH_HOME || path.join(os.homedir(), '.dsh'))
  .replaceAll('${HOME}', os.homedir()).replaceAll('${USERPROFILE}', os.homedir()));
const configFile = path.resolve(expand(opts.config || process.env.DSHU_CONFIG || path.join(HERE, 'config.json')));
const config = readJson(configFile, {}) || {};
const profileDir = path.resolve(expand(opts['profile-dir'] || expand(config.profileDir) || path.join(dshHome, 'profiles', 'desktop')));
const skillsRoot = path.resolve(expand(opts['skills-root'] || expand(config.skillsRoot) || path.join(dshHome, 'skills')));
const token = getToken();

function expand(s) {
  if (typeof s !== 'string') return s;
  return s
    .replaceAll('${DSH_HOME}', dshHome || path.join(os.homedir(), '.dsh'))
    .replaceAll('${HOME}', os.homedir())
    .replaceAll('${USERPROFILE}', os.homedir());
}
function readJson(file, fallback = null) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return fallback; }
}
function getToken() {
  if (process.env.GH_TOKEN) return process.env.GH_TOKEN.trim();
  const tf = expand(config.githubTokenFile || path.join(dshHome, 'secrets', 'github.token'));
  try {
    const v = fs.readFileSync(tf, 'utf8').replace(/\s+/g, '');
    if (v) return v;
  } catch { /* ignore */ }
  try {
    const v = execFileSync('gh', ['auth', 'token'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], timeout: 10000 }).trim();
    if (v) return v;
  } catch { /* ignore */ }
  return '';
}

// ---------- HTTP helpers ----------
async function fetchTimeout(url, { headers = {}, timeout = 30000 } = {}) {
  const ac = new AbortController();
  const t = setTimeout(() => ac.abort(), timeout);
  try {
    return await fetch(url, { headers, signal: ac.signal, redirect: 'follow' });
  } finally {
    clearTimeout(t);
  }
}
async function fetchJson(url, { headers = {}, timeout = 30000 } = {}) {
  const r = await fetchTimeout(url, { headers, timeout });
  if (!r.ok) {
    const err = new Error(`HTTP ${r.status} ${url}`);
    err.status = r.status;
    err.retryAfter = r.headers.get('retry-after');
    err.rateRemaining = r.headers.get('x-ratelimit-remaining');
    err.rateReset = r.headers.get('x-ratelimit-reset');
    throw err;
  }
  return r.json();
}
function ghHeaders(extra = {}) {
  const h = { 'User-Agent': UA, Accept: 'application/vnd.github+json', 'X-GitHub-Api-Version': '2022-11-28', ...extra };
  if (token) h.Authorization = `Bearer ${token}`;
  return h;
}
const skillsShCache = new Map();
let skillsShNextAt = 0;
async function skillsShSearch(query) {
  const q = String(query || '').trim();
  if (q.length < 2) return [];
  if (skillsShCache.has(q)) return skillsShCache.get(q);
  let lastErr = null;
  for (let attempt = 0; attempt < 4; attempt++) {
    // Light client-side pacing between requests; retry 429 with Retry-After/backoff.
    const wait = Math.max(0, skillsShNextAt - Date.now());
    if (wait > 0) await sleep(wait);
    skillsShNextAt = Date.now() + 450;
    try {
      const j = await fetchJson(`${SKILLS_SH}/api/search?q=${encodeURIComponent(q)}`, { headers: { 'User-Agent': UA }, timeout: 20000 });
      const list = Array.isArray(j.skills) ? j.skills : [];
      skillsShCache.set(q, list);
      return list;
    } catch (e) {
      lastErr = e;
      if (e.status !== 429 && e.status !== 503) break;
      const ra = Number(e.retryAfter);
      const delayMs = Number.isFinite(ra) && ra > 0 ? ra * 1000 : 3000 * (attempt + 1);
      await sleep(Math.min(delayMs, 15000));
    }
  }
  console.error(`[skills.sh] query failed (${q}): ${lastErr ? lastErr.message : 'unknown'}`);
  return null;
}

// ---------- local skills ----------
function stripFrontmatter(text) {
  const m = text.match(/^---\s*\r?\n[\s\S]*?\r?\n---\s*(?:\r?\n|$)/);
  return m ? text.slice(m[0].length) : text;
}
function frontmatterName(text, fallback) {
  const m = text.match(/^---\s*\r?\n([\s\S]*?)\r?\n---\s*(?:\r?\n|$)/);
  if (!m) return fallback;
  const n = m[1].match(/^name\s*:\s*["']?([^"'\r\n]+)/m);
  return n ? n[1].trim() : fallback;
}
function frontmatterDesc(text) {
  const m = text.match(/^---\s*\r?\n([\s\S]*?)\r?\n---\s*(?:\r?\n|$)/);
  if (!m) return '';
  const d = m[1].match(/^description\s*:\s*["']?([^"'\r\n]+)/m);
  return d ? d[1].trim().replace(/^[|>]\s*/, '') : '';
}
function loadLocalSkills() {
  const dirs = fs.existsSync(skillsRoot) ? fs.readdirSync(skillsRoot, { withFileTypes: true }) : [];
  const out = [];
  for (const ent of dirs) {
    if (!ent.isDirectory() && !ent.isSymbolicLink()) continue;
    const dir = path.join(skillsRoot, ent.name);
    const file = path.join(dir, 'SKILL.md');
    let text = '';
    try { text = fs.readFileSync(file, 'utf8'); } catch { /* no SKILL.md */ }
    out.push({
      name: ent.name,
      fmName: frontmatterName(text, ent.name),
      text,
      description: frontmatterDesc(text),
    });
  }
  return out.sort((a, b) => a.name.localeCompare(b.name));
}
function mappedSkillNames() {
  const sources = readJson(path.join(HERE, 'skill-sources.json'), { entries: {} }) || {};
  const merged = { ...(sources.entries || {}), ...(config.skillSources || {}) };
  return new Set(Object.keys(merged));
}
function normText(s) {
  return stripFrontmatter(String(s || '')).toLowerCase().replace(/\s+/g, ' ').trim();
}
function shingles(s, n = 5) {
  const set = new Set();
  for (let i = 0; i + n <= s.length; i++) set.add(s.slice(i, i + n));
  return set;
}
function jaccard(a, b) {
  if (!a.size && !b.size) return 1;
  if (!a.size || !b.size) return 0;
  const [small, big] = a.size <= b.size ? [a, b] : [b, a];
  let inter = 0;
  for (const x of small) if (big.has(x)) inter++;
  return inter / (a.size + b.size - inter);
}
function similarity(localText, remoteText) {
  const rawA = stripFrontmatter(String(localText || ''));
  const rawB = stripFrontmatter(String(remoteText || ''));
  const la = new Set(rawA.split('\n').map(x => x.trim().replace(/\s+/g, ' ')).filter(Boolean));
  const lb = new Set(rawB.split('\n').map(x => x.trim().replace(/\s+/g, ' ')).filter(Boolean));
  const lineScore = jaccard(la, lb);
  const a = normText(localText), b = normText(remoteText);
  if (!a || !b) return lineScore;
  const charScore = jaccard(shingles(a), shingles(b));
  return Math.max(lineScore, charScore);
}
function confidenceOf(sim, hasFile) {
  if (!hasFile) return 'name-only';
  if (sim >= 0.62) return 'high';
  if (sim >= 0.35) return 'medium';
  return 'low';
}

// ---------- GitHub candidate resolution ----------
const treeCache = new Map();
async function repoTree(repo) {
  if (!repo) return null;
  if (treeCache.has(repo)) return treeCache.get(repo);
  let tree = null;
  try {
    const j = await fetchJson(`https://api.github.com/repos/${repo}/git/trees/HEAD?recursive=1`, { headers: ghHeaders(), timeout: 40000 });
    tree = Array.isArray(j.tree) ? j.tree : null;
  } catch { tree = null; }
  treeCache.set(repo, tree);
  return tree;
}
function encodePath(p) {
  return String(p).split('/').map(encodeURIComponent).join('/');
}
async function rawText(repo, file) {
  try {
    const r = await fetchTimeout(`https://raw.githubusercontent.com/${repo}/HEAD/${encodePath(file)}`, { headers: { 'User-Agent': UA }, timeout: 20000 });
    if (!r.ok) return null;
    return await r.text();
  } catch { return null; }
}
async function resolveSubtree(repo, wantedNames) {
  const wanted = new Set(wantedNames.filter(Boolean).map(x => String(x).toLowerCase()));
  // Prefer one cached repo tree lookup; fall back to a few conventional raw paths only if the tree is unavailable.
  const tree = await repoTree(repo);
  if (tree) {
    const cands = [];
    for (const e of tree) {
      if (e.type !== 'blob') continue;
      if (!/(^|\/)SKILL\.md$/i.test(e.path)) continue;
      const dir = path.posix.dirname(e.path);
      const parent = path.posix.basename(dir).toLowerCase();
      if (wanted.has(parent)) cands.push({ subtree: dir, file: e.path, score: e.path.length });
    }
    cands.sort((a, b) => a.score - b.score);
    for (const c of cands.slice(0, 2)) {
      const t = await rawText(repo, c.file);
      if (t !== null) return { subtree: c.subtree, file: c.file, text: t, tree: true };
    }
    return null;
  }
  for (const name of wanted) {
    for (const prefix of [`skills/${name}`, `.claude/skills/${name}`, `.agents/skills/${name}`, name, `cli/assets/skills/${name}`]) {
      const t = await rawText(repo, `${prefix}/SKILL.md`);
      if (t !== null) return { subtree: prefix, file: `${prefix}/SKILL.md`, text: t, tree: false };
    }
  }
  return null;
}
function makeCandidate(hit, extra = {}) {
  return {
    repo: hit.source || hit.repo,
    skillId: hit.skillId || hit.name || '',
    name: hit.name || '',
    installs: hit.installs ?? hit.installsCount ?? 0,
    via: hit.via || 'skills.sh',
    ...extra,
  };
}

let deepSearches = 0;
let deepRateLimited = false;
const DEEP_DELAY_MS = 6500;
function sleep(ms) { return new Promise(r => setTimeout(r, ms)); }
async function deepCodeSearch(rawName, perPage = 5) {
  if (!token || deepRateLimited) return [];
  const q = `filename:SKILL.md "${String(rawName).replace(/"/g, ' ')}"`;
  let result;
  if (deepSearches > 0) await sleep(DEEP_DELAY_MS);
  try {
    result = await fetchJson(`https://api.github.com/search/code?q=${encodeURIComponent(q)}&per_page=${perPage}`, { headers: ghHeaders(), timeout: 30000 });
  } catch (e) {
    if (e.status === 403 || e.status === 429) {
      deepRateLimited = true;
      console.error(`[github] code search rate limited / unavailable; stopping --deep. ${e.rateRemaining === '0' ? 'quota exhausted.' : ''}`);
    } else {
      console.error(`[github] code search failed: ${e.message}`);
    }
    return [];
  }
  deepSearches++;
  return Array.isArray(result.items) ? result.items : [];
}

function candidateFromItem(repo, file, pathKind = 'tree') {
  const dir = path.posix.dirname(file);
  return { repo, subtree: dir === '.' ? '' : dir, file, pathKind };
}
async function evaluateCandidate(local, cand) {
  let file = cand.file;
  let subtree = cand.subtree;
  let remoteText = null;
  if (!file) {
    const r = await resolveSubtree(cand.repo, [local.name, local.fmName, cand.skillId, cand.name]);
    if (r) { file = r.file; subtree = r.subtree; remoteText = r.text; }
  }
  if (!file) {
    const r = await resolveSubtree(cand.repo, [local.name, local.fmName]);
    if (r) { file = r.file; subtree = r.subtree; remoteText = r.text; }
  }
  if (!remoteText && file) remoteText = await rawText(cand.repo, file);
  const hasFile = remoteText !== null;
  const sim = hasFile ? similarity(local.text, remoteText) : 0;
  return {
    ...cand,
    subtree: subtree || cand.subtree || '',
    file: file || cand.file || '',
    similarity: Number(sim.toFixed(3)),
    confidence: confidenceOf(sim, hasFile),
    hasFile,
  };
}
function rankCandidate(c) {
  const rank = { high: 3, medium: 2, 'name-only': 1, low: 0 }[c.confidence] ?? 0;
  return [rank, c.similarity || 0, Number(c.installs) || 0];
}
function sortCandidates(cands) {
  return cands.sort((a, b) => {
    const ra = rankCandidate(a), rb = rankCandidate(b);
    for (let i = 0; i < ra.length; i++) if (ra[i] !== rb[i]) return rb[i] - ra[i];
    return String(a.repo).localeCompare(String(b.repo));
  });
}

async function findUpstreamCandidates(local) {
  const names = [...new Set([local.name, local.fmName].filter(Boolean))];
  const seen = new Set();
  const cands = [];
  let queryFailed = false;
  const add = (hit) => {
    const key = `${hit.source}\u0000${hit.skillId}\u0000${hit.name}`.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    cands.push(makeCandidate(hit));
  };
  for (const q of names) {
    const list = await skillsShSearch(q);
    if (list === null) { queryFailed = true; continue; }
    const lowerNames = new Set([local.name, local.fmName].map(x => x.toLowerCase()));
    for (const s of list) {
      const id = String(s.skillId || '').toLowerCase();
      const nm = String(s.name || '').toLowerCase();
      if (lowerNames.has(id) || lowerNames.has(nm)) add(s);
    }
  }
  const evaluated = [];
  const topHits = cands.sort((a, b) => Number(b.installs) - Number(a.installs)).slice(0, 3);
  for (const c of topHits) {
    evaluated.push(await evaluateCandidate(local, c));
  }
  return { candidates: sortCandidates(evaluated), queryFailed };
}

function candidateLine(c) {
  const sim = c.hasFile ? c.similarity.toFixed(2) : '-';
  const sub = c.subtree ? ` [${c.subtree}]` : '';
  return `${c.repo}${sub} (${c.confidence}, sim=${sim}${c.installs ? `, installs=${c.installs}` : ''})`;
}

async function cmdUpstream() {
  const limit = Math.max(1, parseInt(opts.limit || '25', 10) || 25);
  const deepLimit = Math.max(0, parseInt(opts['deep-limit'] || '5', 10) || 5);
  const minSim = parseFloat(opts['min-similarity'] || '0.55') || 0.55;
  const mapped = mappedSkillNames();
  const all = loadLocalSkills();
  let targets = all.filter(s => !mapped.has(s.name));
  if (opts['include-mapped']) targets = all;
  if (opts.skill) {
    const needle = String(opts.skill).toLowerCase();
    targets = all.filter(s => s.name.toLowerCase().includes(needle) || s.fmName.toLowerCase().includes(needle));
  }
  targets = targets.slice(0, limit);
  const results = [];
  // Light concurrency for skills.sh lookups (no GitHub calls unless a hit exists).
  let cursor = 0;
  async function worker() {
    while (cursor < targets.length) {
      const local = targets[cursor++];
      const found = await findUpstreamCandidates(local);
      results.push({ skill: local.name, fmName: local.fmName, candidates: found.candidates, queryFailed: found.queryFailed });
    }
  }
  await Promise.all(Array.from({ length: Math.min(2, targets.length) }, worker));
  // Optional deep fallback: GitHub code search, sequential because of strict rate limits.
  if (opts.deep) {
    let deepUsed = 0;
    for (const r of results) {
      if (deepUsed >= deepLimit) break;
      if (r.candidates.some(c => c.confidence === 'high')) continue;
      const local = targets.find(t => t.name === r.skill);
      if (!local) continue;
      deepUsed++;
      const items = await deepCodeSearch(local.fmName || local.name, 5);
      const seen = new Set(r.candidates.map(c => `${c.repo}\u0000${c.subtree}`));
      const extra = [];
      for (const it of items) {
        const repo = it.repository?.full_name;
        const file = it.path;
        if (!repo || !file) continue;
        const base = candidateFromItem(repo, file, 'code-search');
        const key = `${base.repo}\u0000${base.subtree}`;
        if (seen.has(key)) continue;
        seen.add(key);
        const ev = await evaluateCandidate(local, { ...base, via: 'github-code-search', installs: 0 });
        if (ev.hasFile && ev.similarity >= 0.25) extra.push(ev);
      }
      r.candidates = sortCandidates([...r.candidates, ...extra]);
    }
  }
  results.sort((a, b) => a.skill.localeCompare(b.skill));

  const applied = [];
  if (opts.apply) {
    const cfgPath = configFile;
    const cfg = readJson(cfgPath, {}) || {};
    let changed = false;
    for (const r of results) {
      const best = r.candidates[0];
      if (!best) continue;
      if (!best.hasFile || !best.subtree || best.confidence !== 'high' || best.similarity < minSim) continue;
      if (mapped.has(r.skill)) continue;
      cfg.skillSources = cfg.skillSources || {};
      cfg.skillSources[r.skill] = {
        strategy: 'github-subtree',
        repo: best.repo,
        subtree: best.subtree,
        version_from: 'commit',
        note: `discovered via ${best.via || 'skills.sh'} (sim=${best.similarity})`,
      };
      applied.push({ skill: r.skill, ...cfg.skillSources[r.skill] });
      changed = true;
    }
    if (changed) {
      if (fs.existsSync(cfgPath)) fs.copyFileSync(cfgPath, `${cfgPath}.bak-discover-${Date.now()}`);
      fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2) + '\n');
    }
  }

  const out = { generatedAt: new Date().toISOString(), skillsRoot, mappedCount: mapped.size, scanned: targets.length, applied, results };
  if (opts.out) fs.writeFileSync(path.resolve(opts.out), JSON.stringify(out, null, 2) + '\n');
  if (opts.json) {
    console.log(JSON.stringify(out, null, 2));
    return;
  }
  const qFailed = results.filter(r => r.queryFailed).length;
  console.log(`Skills root: ${skillsRoot}`);
  console.log(`Mapped: ${mapped.size}; probed: ${targets.length}${opts.deep ? ` (deep=${Math.min(deepLimit, deepSearches)} search${deepSearches === 1 ? '' : 'es'})` : ''}${qFailed ? `; skills.sh query failed: ${qFailed}` : ''}`);
  console.log('');
  const rows = [];
  for (const r of results) {
    const c = r.candidates[0];
    rows.push({ skill: r.skill, candidate: c ? candidateLine(c) : (r.queryFailed ? '(query failed — retry later)' : '(no exact-name candidate)') });
  }
  const w = Math.max(14, ...rows.map(r => r.skill.length));
  for (const row of rows) console.log(`${row.skill.padEnd(w)}  ${row.candidate}`);
  if (applied.length) {
    console.log(`\nApplied ${applied.length} mapping(s) to ${configFile}:`);
    for (const a of applied) console.log(`  ${a.skill} -> ${a.repo} [${a.subtree}]`);
  } else if (opts.apply) {
    console.log('\nNo mapping applied (requires a high-confidence content match with a resolved subtree).');
  }
  if (deepRateLimited) console.log('\nNote: GitHub code search was rate-limited; rerun later or raise --deep-limit.');
  console.log('\nTip: review candidates, then re-run with --apply (only high-confidence matches are written).');
}

// ---------- new skills via skills.sh ----------
async function cmdSkills() {
  const query = opts.query;
  if (!query || String(query).trim().length < 2) {
    console.error('用法: node scripts/dsh-discover.mjs skills --query <关键词> [--limit 20]');
    process.exit(2);
  }
  const limit = Math.max(1, parseInt(opts.limit || '20', 10) || 20);
  const local = loadLocalSkills();
  const installed = new Set();
  for (const s of local) { installed.add(s.name.toLowerCase()); installed.add(s.fmName.toLowerCase()); }
  const list = await skillsShSearch(query);
  if (list === null) {
    console.error('skills.sh 查询失败（已重试）；请稍后再试。');
    process.exit(1);
  }
  const fresh = list.filter(s => {
    const id = String(s.skillId || '').toLowerCase();
    const nm = String(s.name || '').toLowerCase();
    return !installed.has(id) && !installed.has(nm);
  }).slice(0, limit);
  if (opts.json) return console.log(JSON.stringify({ query, total: list.length, skills: fresh }, null, 2));
  console.log(`skills.sh query "${query}": ${list.length} hit(s), ${fresh.length} new (of top ${limit})`);
  for (const [i, s] of fresh.entries()) {
    console.log(`${String(i + 1).padStart(2)}. ${s.name || s.skillId}  (${s.installs ?? 0} installs)`);
    console.log(`    ${s.source}  [skillId=${s.skillId}]`);
  }
  if (!fresh.length) console.log('No new skills in these results.');
}

// ---------- new plugins via public catalog ----------
function normalizeRepoUrl(u) {
  return String(u || '').toLowerCase().replace(/^git\+/, '').replace(/^https?:\/\//, '').replace(/^github\.com[:/]/, '').replace(/\.git$/, '').replace(/\/+$/, '').replace(/^www\./, '');
}
function catalogVersion(p) {
  const vers = Array.isArray(p.versions) ? p.versions : [];
  if (!vers.length) return null;
  return vers.slice().sort((a, b) => (b.publishTimestamp || 0) - (a.publishTimestamp || 0))[0];
}
async function loadPluginCatalog(refresh) {
  const cacheDir = path.join(dshHome, 'cache', 'dsh-discover');
  const cacheFile = path.join(cacheDir, 'plugin-index.json');
  const maxAge = 24 * 60 * 60 * 1000;
  let stat = null;
  try { stat = fs.statSync(cacheFile); } catch { /* ignore */ }
  if (!refresh && stat && Date.now() - stat.mtimeMs < maxAge) {
    const c = readJson(cacheFile, null);
    if (c && Array.isArray(c.plugins)) return { catalog: c, source: `cache ${cacheFile}` };
  }
  try {
    const c = await fetchJson(CATALOG_URL, { headers: { 'User-Agent': UA }, timeout: 90000 });
    if (!Array.isArray(c.plugins)) throw new Error('catalog has no plugins array');
    fs.mkdirSync(cacheDir, { recursive: true });
    fs.writeFileSync(cacheFile, JSON.stringify(c));
    return { catalog: c, source: 'fetched ' + CATALOG_URL };
  } catch (e) {
    if (stat) {
      const c = readJson(cacheFile, null);
      if (c && Array.isArray(c.plugins)) return { catalog: c, source: `stale cache ${cacheFile} (${e.message})` };
    }
    throw e;
  }
}
async function cmdPlugins() {
  const limit = Math.max(1, parseInt(opts.limit || '30', 10) || 30);
  const { catalog, source } = await loadPluginCatalog(Boolean(opts.refresh));
  const pkg = readJson(path.join(profileDir, 'package.json'), {}) || {};
  const deps = Object.keys({ ...(pkg.dependencies || {}), ...(pkg.optionalDependencies || {}), ...(pkg.devDependencies || {}) });
  const installedRepos = new Set();
  for (const dep of deps) {
    const pj = readJson(path.join(profileDir, 'node_modules', ...dep.split('/'), 'package.json'), null);
    if (!pj) continue;
    let repo = pj.repository;
    if (repo && typeof repo === 'object') repo = repo.url;
    const key = normalizeRepoUrl(repo);
    if (key) installedRepos.add(key);
  }
  const installedLower = new Set(deps.map(x => x.toLowerCase()));
  const query = opts.query ? String(opts.query).toLowerCase() : '';
  const category = opts.category ? String(opts.category).toLowerCase() : '';
  const candidates = [];
  for (const p of catalog.plugins) {
    const name = String(p.name || '');
    const title = String(p.title || '');
    const repo = normalizeRepoUrl(p.repository?.url || '');
    const isInstalled = installedLower.has(name.toLowerCase())
      || [...installedLower].some(d => d.endsWith('/' + name.toLowerCase()))
      || (repo && installedRepos.has(repo))
      || (title && installedRepos.has(normalizeRepoUrl(title)));
    if (isInstalled) continue;
    const cat = String(p.metadata?.category || '').toLowerCase();
    if (category && cat !== category) continue;
    const de = String(p.description?.en || '');
    const dz = String(p.description?.zh || '');
    const hay = `${name} ${title} ${de} ${dz} ${cat} ${(p.metadata?.keywords || []).join(' ')} ${p.repository?.url || ''}`.toLowerCase();
    if (query && !hay.includes(query)) continue;
    const v = catalogVersion(p) || {};
    const ts = Number(v.publishTimestamp || 0) || 0;
    let relevance = 0;
    if (query) {
      if (name.toLowerCase().startsWith(query)) relevance = 0;
      else if (name.toLowerCase().includes(query)) relevance = 1;
      else if (title.toLowerCase().includes(query)) relevance = 2;
      else relevance = 3;
    }
    candidates.push({
      name: p.name,
      title: p.title,
      version: v.version || '',
      updated: ts ? new Date(ts * 1000).toISOString().slice(0, 10) : '',
      category: p.metadata?.category || '',
      repository: p.repository?.url || '',
      homepage: p.homepage || '',
      description: (dz || de || '').replace(/\s+/g, ' ').trim(),
      npm: v.source?.type === 'npm',
      relevance,
      ts,
    });
  }
  candidates.sort((a, b) => (query ? a.relevance - b.relevance : 0) || b.ts - a.ts || a.name.localeCompare(b.name));
  const out = candidates.slice(0, limit);
  if (opts.json) {
    console.log(JSON.stringify({ source, catalogSize: catalog.plugins.length, installedCount: deps.length, query: query || null, category: category || null, totalMatches: candidates.length, plugins: out }, null, 2));
    return;
  }
  console.log(`Catalog: ${catalog.plugins.length} plugins (${source}); installed deps: ${deps.length}; matched new: ${candidates.length}; showing ${out.length}`);
  if (!query && !category) console.log('(sorted by latest publish; use --query or --category to filter)');
  console.log('');
  for (const [i, p] of out.entries()) {
    const desc = p.description.length > 180 ? p.description.slice(0, 177) + '...' : p.description;
    console.log(`${String(i + 1).padStart(3)}. ${p.name} @ ${p.version || '?'}  ${p.updated ? `(${p.updated})` : ''}${p.category ? ` [${p.category}]` : ''}`);
    console.log(`     repo: ${p.repository || '-'}`);
    if (desc) console.log(`     ${desc}`);
  }
  if (!out.length) console.log('No candidates for this filter.');
}

// ---------- dispatch ----------
try {
  switch (cmd) {
    case 'upstream': await cmdUpstream(); break;
    case 'skills': await cmdSkills(); break;
    case 'plugins': await cmdPlugins(); break;
    default:
      console.error(`Unknown command: ${cmd}`);
      printHelp();
      process.exit(2);
  }
} catch (e) {
  console.error(`dsh-discover error: ${e.message}`);
  process.exit(1);
}
