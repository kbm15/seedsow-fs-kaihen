'use strict';

// tests/run-all.cjs — run all Patch 1 offline checks (Lua 5.1 + Node loopback tests).
// Never contacts a console; strips NS2_CONSOLE/NS2_HOST from child environments.

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.resolve(__dirname, '..');
const env = {...process.env};
delete env.NS2_CONSOLE;
delete env.NS2_HOST;

let failed = 0;
function step(label, cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, {cwd: ROOT, env, encoding: 'utf8', ...opts});
  const ok = r.status === 0;
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${label}`);
  if (!ok) {
    failed++;
    if (r.stdout) process.stdout.write(r.stdout);
    if (r.stderr) process.stderr.write(r.stderr);
  } else if (r.stdout && opts.showOutput) {
    process.stdout.write(r.stdout);
  }
  return ok;
}

// 1. Lua 5.1 syntax
const luaFiles = fs.readdirSync(path.join(ROOT, 'lua')).filter(f => f.endsWith('.lua')).sort();
for (const f of luaFiles) {
  step(`luac5.1 -p lua/${f}`, 'luac5.1', ['-p', `lua/${f}`]);
}

// 2. Lua 5.1 mock tests
step('lua5.1 tests/test_s2_prog.lua', 'lua5.1', ['tests/test_s2_prog.lua'], {showOutput: true});
step('lua5.1 tests/test_trace_wiring.lua', 'lua5.1', ['tests/test_trace_wiring.lua'], {showOutput: true});

// 3. Node syntax checks
step('node --check tools/s2-trace.cjs', process.execPath, ['--check', 'tools/s2-trace.cjs']);
step('node --check tools/upload-semi-untethered.cjs', process.execPath, ['--check', 'tools/upload-semi-untethered.cjs']);
for (const f of fs.readdirSync(path.join(ROOT, 'tests')).filter(f => f.endsWith('.cjs')).sort()) {
  step(`node --check tests/${f}`, process.execPath, ['--check', `tests/${f}`]);
}

// 4. Node tests (loopback-only)
step('node tests/test_s2_trace_tool.cjs', process.execPath, ['tests/test_s2_trace_tool.cjs'], {showOutput: true});
step('node tests/test_wire_patch1.cjs', process.execPath, ['tests/test_wire_patch1.cjs'], {showOutput: true});

// 5. Uploader check (always --check)
step('node tools/upload-semi-untethered.cjs --check', process.execPath, ['tools/upload-semi-untethered.cjs', '--check']);

console.log(failed === 0 ? '\nALL OFFLINE CHECKS PASSED' : `\n${failed} CHECK(S) FAILED`);
process.exit(failed === 0 ? 0 : 1);
