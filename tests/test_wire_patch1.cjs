'use strict';

// tests/test_wire_patch1.cjs — offline wire-cap, line-count, inline-Lua syntax,
// changed-file allowlist and trace-marker audit for Patch 1.
// Never contacts any console; runs only local commands.

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..');
const LUA_DIR = path.join(ROOT, 'lua');
const UPLOADER = path.join(ROOT, 'tools', 'upload-semi-untethered.cjs');
const WIRE_CAP = 28600;

let passed = 0, failed = 0;
function check(cond, msg) {
  if (cond) { passed++; }
  else { failed++; console.error('FAIL: ' + msg); }
}
function section(name) { console.log('# ' + name); }
function run(cmd, args, opts = {}) {
  return spawnSync(cmd, args, {
    cwd: ROOT,
    encoding: 'utf8',
    env: (() => { const e = {...process.env}; delete e.NS2_CONSOLE; delete e.NS2_HOST; return e; })(),
    ...opts,
  });
}

// 1. Uploader --check must pass --------------------------------------------------------------
section('uploader --check');
{
  const r = run(process.execPath, ['tools/upload-semi-untethered.cjs', '--check']);
  check(r.status === 0, 'uploader --check exits 0 (stderr: ' + (r.stderr || '').trim() + ')');
  check((r.stdout || '').includes('All files verified'), 'uploader --check prints All files verified');
}

// 2. Extract stripLuaComments/prepareWireBytes and FILES in memory --------------------------
section('wire sizes and line-count preservation');
const src = fs.readFileSync(UPLOADER, 'utf8');
const sIdx = src.indexOf('function stripLuaComments(');
const eIdx = src.indexOf('function httpRequest(', sIdx);
check(sIdx > 0 && eIdx > sIdx, 'found stripLuaComments/prepareWireBytes source');
const prepSrc = src.slice(sIdx, eIdx);
const prepFactory = new Function('fs', 'path', 'LUA_DIR',
  'const WIRE_CAP = 28600;\n' + prepSrc + '\nreturn {stripLuaComments, prepareWireBytes, WIRE_CAP};');
const {stripLuaComments, prepareWireBytes, WIRE_CAP: extractedCap} = prepFactory(fs, path, LUA_DIR);
check(extractedCap === WIRE_CAP, 'WIRE_CAP is 28600');

const filesMatch = src.match(/const FILES = \[([\s\S]*?)\];/);
check(!!filesMatch, 'found FILES array');
const FILES = [];
if (filesMatch) {
  const re = /'([^']+)'/g;
  let m;
  while ((m = re.exec(filesMatch[1]))) FILES.push(m[1]);
}
check(FILES.length === 25, 'FILES has 25 entries in Patch 1, got ' + FILES.length);
const progIdx = FILES.indexOf('s2_prog.lua');
const promIdx = FILES.indexOf('s2_promote.lua');
check(progIdx >= 0, 'FILES includes s2_prog.lua');
check(progIdx >= 0 && promIdx === progIdx + 1, 's2_prog.lua sits immediately before s2_promote.lua');

const wireSizes = {};
for (const name of FILES) {
  const full = path.join(LUA_DIR, name);
  const raw = fs.readFileSync(full, 'utf8').replace(/\r\n/g, '\n');
  const stripped = stripLuaComments(raw);
  const rawLines = raw.split('\n').length;
  const wireLines = stripped.split('\n').length;
  check(rawLines === wireLines, `${name}: comment stripping preserves line count (${rawLines} vs ${wireLines})`);
  const wire = prepareWireBytes(full);
  wireSizes[name] = wire.length;
  check(wire.length > 0 && wire.length <= WIRE_CAP, `${name}: wire ${wire.length} <= ${WIRE_CAP}`);
}
check(wireSizes['s2_promote.lua'] <= 28300,
  `s2_promote.lua wire ${wireSizes['s2_promote.lua']} leaves >=300 B margin`);
check(wireSizes['s2_prog.lua'] <= 8000,
  `s2_prog.lua wire ${wireSizes['s2_prog.lua']} <= 8000`);
for (const [name, sz] of Object.entries(wireSizes)) {
  console.log(`  ${name.padEnd(16)} wire=${String(sz).padStart(5)} margin=${String(WIRE_CAP - sz).padStart(5)}`);
}

// 3. Inline commitLua syntax must be valid Lua 5.1 ------------------------------------------
section('inline commitLua Lua 5.1 syntax');
{
  const start = src.indexOf('const commitLua = Buffer.from([');
  check(start >= 0, 'found commitLua array');
  const arrStart = src.indexOf('[', start);
  const arrEnd = src.indexOf('].join(', arrStart);
  check(arrStart > 0 && arrEnd > arrStart, 'found commitLua array bounds');
  const arrText = src.slice(arrStart, arrEnd + 1);
  let luaText = null;
  try {
    luaText = new Function('return ' + arrText + '.join("\\n");')();
  } catch (e) {
    check(false, 'could not evaluate commitLua array literal: ' + e.message);
  }
  if (luaText !== null) {
    check(luaText.includes('s2_prog.log') && luaText.includes('s2_trace_on.flag'),
      'commitLua cleanup deletes s2_prog.log and s2_trace_on.flag');
    const r = run('luac5.1', ['-p', '-'], {input: luaText});
    check(r.status === 0, 'inline commitLua passes luac5.1 -p - (stderr: ' + (r.stderr || '').trim() + ')');
  }
}

// 4. Changed-file allowlist -----------------------------------------------------------------
section('changed-file allowlist');
{
  const allowed = new Set([
    'lua/s2_promote.lua', 'lua/s2_scan.lua', 'lua/s2_wavecore.lua',
    'lua/s2_main.lua', 'lua/exploita2.lua',
    'tools/upload-semi-untethered.cjs', 'README.md',
  ]);
  const forbidden = [
    'lua/s2_kaihen.lua', 'lua/s2_kh_ro.lua', 'lua/s2_fshlp.lua', 'lua/s2_fs.lua',
    'lua/s2_rt.lua', 'lua/s2_prim.lua', 'lua/s2_race.lua', 'lua/s2_wave.lua',
    'lua/s2_guard.lua', 'lua/s2_seed.lua', 'lua/s2_alloc.lua',
  ];
  const unstaged = run('git', ['diff', '--name-only']);
  const staged = run('git', ['diff', '--cached', '--name-only']);
  check(unstaged.status === 0, 'git diff --name-only succeeded');
  check(staged.status === 0 && (staged.stdout || '').trim() === '', 'no staged changes (nothing git-added)');
  const changed = (unstaged.stdout || '').split('\n').map(x => x.trim()).filter(Boolean);
  for (const f of changed) {
    check(allowed.has(f), `modified tracked file is allowlisted: ${f}`);
  }
  for (const f of forbidden) {
    check(!changed.includes(f), `forbidden file not modified: ${f}`);
  }
  console.log('  modified tracked files: ' + (changed.join(', ') || '(none)'));
}

// 5. Trace source audit and marker presence -------------------------------------------------
section('trace source audit');
{
  const prog = fs.readFileSync(path.join(LUA_DIR, 's2_prog.lua'), 'utf8');
  check(!/packet\s*\(\s*18\b/.test(prog), 's2_prog.lua never builds packet(18, ...)');
  check(!/open_sd|OpenSdCard/i.test(prog), 's2_prog.lua has no SD open references');
  check(!/rootSession|rootClones/.test(prog), 's2_prog.lua never uses rootSession/rootClones');
  check(/S2_TRACE_REMOVE/.test(prog), 's2_prog.lua is marked S2_TRACE_REMOVE');

  const markerFiles = [
    'lua/s2_prog.lua', 'lua/s2_promote.lua', 'lua/s2_scan.lua', 'lua/s2_wavecore.lua',
    'lua/s2_main.lua', 'lua/exploita2.lua', 'tools/upload-semi-untethered.cjs', 'README.md',
  ];
  for (const f of markerFiles) {
    const txt = fs.readFileSync(path.join(ROOT, f), 'utf8');
    check(txt.includes('S2_TRACE_REMOVE'), `${f} carries S2_TRACE_REMOVE marker`);
  }

  const traceTool = fs.readFileSync(path.join(ROOT, 'tools', 's2-trace.cjs'), 'utf8');
  check(traceTool.includes('require.main === module'), 's2-trace.cjs has require.main guard');
  check(/module\.exports\s*=/.test(traceTool), 's2-trace.cjs exports functions for tests');
  check(!/commitSaveData\s*\(/.test(traceTool.replace(/fs_commit_save_data/g, '')), 's2-trace.cjs uses N.call_deep commit pattern');
}

// 6. User hardware log untouched (size only; read-only stat) --------------------------------
section('reference log untouched');
{
  const logPath = path.resolve(ROOT, '..', 'seedsow_run.log');
  if (fs.existsSync(logPath)) {
    const st = fs.statSync(logPath);
    check(st.size === 17828, `seedsow_run.log size still 17828 (got ${st.size})`);
  } else {
    console.log('  (seedsow_run.log not present in this environment; skipped size check)');
  }
}

console.log(`test_wire_patch1: ${passed} passed, ${failed} failed`);
process.exit(failed > 0 ? 1 : 0);
