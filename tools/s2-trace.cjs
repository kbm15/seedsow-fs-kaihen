#!/usr/bin/env node
'use strict';

// tools/s2-trace.cjs — [S2_TRACE_REMOVE] PC-side control for the temporary
// default-off Stage B progress trace on Seedsow Lullaby.
//
// The console launcher's stock HTTP server (press Y at the launcher, port 8080)
// exposes /save (PUT), /delete (DELETE) and /eval (POST). This tool:
//   on   -> creates save:/s2_trace_on.flag and commits save:
//   off  -> deletes save:/s2_trace_on.flag and commits save:
//   read -> reads save:/s2_prog.log via /eval and prints the trace + largest gaps
//
// s2_prog.lua buffers trace milestones in RAM during promotion (zero fsp-srv I/O)
// and flushes save:/s2_prog.log only at a verified-safe end of run.
// This tool never opens SD through the exploit and never runs s2_main.

const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const TOOLS_DIR = __dirname;
const ROOT_DIR = path.resolve(TOOLS_DIR, '..');
const LOCAL_HOST_FILE = path.join(TOOLS_DIR, 'console-host.txt');
const SIBLING_HOST_FILE = path.resolve(ROOT_DIR, '..', 'seedsow-fs-kaihen', 'tools', 'console-host.txt');
const DEFAULT_PORT = 8080;
const FLAG_PATH = 's2_trace_on.flag';
const TRACE_SAVE_PATH = 'save:/s2_prog.log';

function validateHost(host) {
  const value = String(host || '').trim();
  if (!/^[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$/.test(value)) {
    throw Error(`Invalid IPv4 address or hostname: ${value}`);
  }
  return value;
}

function resolveHost(explicitHost) {
  if (explicitHost) return validateHost(explicitHost);
  const fromEnv = (process.env.NS2_CONSOLE || process.env.NS2_HOST || '').trim();
  if (fromEnv) return validateHost(fromEnv);
  for (const file of [LOCAL_HOST_FILE, SIBLING_HOST_FILE]) {
    try {
      const first = fs.readFileSync(file, 'utf8').split(/\r?\n/)[0].trim();
      if (first) return validateHost(first);
    } catch { /* try next */ }
  }
  throw Error(
    'No Switch 2 IP address specified. Pass --host <switch-ip>, set NS2_CONSOLE=<switch-ip>, ' +
    'or write the IP into tools/console-host.txt (this tool never writes that file).');
}

function httpRequest(host, port, method, pathname, body, timeoutMs = 20000) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      host, port, path: pathname, method,
      headers: {'content-type': 'text/plain', 'content-length': body.length},
    }, res => {
      const parts = [];
      res.on('data', p => parts.push(p));
      res.on('error', reject);
      res.on('end', () => {
        const text = Buffer.concat(parts).toString('utf8');
        if (res.statusCode !== 200) {
          const err = Error(`${method} ${pathname}: HTTP ${res.statusCode} ${text.slice(0, 200).trim()}`);
          err.statusCode = res.statusCode;
          return reject(err);
        }
        resolve(text);
      });
    });
    req.setTimeout(timeoutMs, () => req.destroy(Error(`${method} ${pathname}: timeout after ${timeoutMs} ms`)));
    req.on('error', reject);
    req.end(body);
  });
}

function commitSaveLua() {
  return [
    'local N = _G.n2h',
    'if not N then print("commit_rc=0xffffffff no_n2h") return end',
    'local s = "save\\0"',
    'local p = N.str_addr(s) + 0x18',
    'local fn = (N.offsets_sdk and N.offsets_sdk.fs_commit_save_data) and N.sdk("fs_commit_save_data") or (N.sdk_base + 0x0a7f70)',
    'local r = N.call_deep(fn, p, 0, 0, 0, 0)',
    'print(string.format("commit_rc=0x%x", r or -1))',
  ].join('\n');
}

function readTraceLua() {
  return [
    'local f = io.open("save:/s2_prog.log", "rb")',
    'if not f then print("NO_TRACE_FILE") else local s = f:read("*a"); f:close(); local out = (s or ""):gsub("%z+$", ""); print(out) end',
  ].join('\n');
}

function summarizeTrace(text, topN = 10) {
  const lines = String(text || '').replace(/\r\n/g, '\n').split('\n');
  const points = [];
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(/^(\d+(?:\.\d+)?)\s+(\S+)\s+(.*)$/);
    if (m) points.push({index: i, t: Number(m[1]), tag: m[2], msg: m[3], line: lines[i]});
  }
  const gaps = [];
  for (let i = 1; i < points.length; i++) {
    gaps.push({
      gap: points[i].t - points[i - 1].t,
      from: points[i - 1],
      to: points[i],
    });
  }
  gaps.sort((a, b) => b.gap - a.gap);
  const top = gaps.slice(0, topN);
  const summaryLines = top.map(g =>
    `${g.gap.toFixed(1).padStart(8)} ms  [${g.from.t.toFixed(1)} -> ${g.to.t.toFixed(1)}]  ` +
    `${g.from.tag} ${g.from.msg}  ==>  ${g.to.tag} ${g.to.msg}`);
  return {points, gaps: top, summaryLines};
}

function parseArgs(argv) {
  const out = {command: null, host: null, port: DEFAULT_PORT, outFile: null};
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--host' || arg === '--ip') {
      if (!argv[i + 1]) throw Error(`${arg} requires a value`);
      out.host = argv[++i];
    } else if (arg === '--port') {
      const p = Number(argv[++i]);
      if (!Number.isInteger(p) || p < 1 || p > 65535) throw Error('Invalid --port value');
      out.port = p;
    } else if (arg === '--out') {
      if (!argv[i + 1]) throw Error('--out requires a local file path');
      out.outFile = argv[++i];
    } else if (!arg.startsWith('--') && !out.command) {
      out.command = arg;
    } else {
      throw Error(`Unknown argument: ${arg}`);
    }
  }
  if (!out.command || !['on', 'off', 'read'].includes(out.command)) {
    throw Error('Usage: node tools/s2-trace.cjs on|off|read --host <ip> [--port 8080] [--out <localfile>]');
  }
  return out;
}

async function runCommand(command, opts = {}) {
  const host = resolveHost(opts.host);
  const port = opts.port || DEFAULT_PORT;
  const request = opts.request || ((m, p, b) => httpRequest(host, port, m, p, b));
  const log = opts.log || ((s) => console.log(s));
  const result = {command, host, port, ok: false};

  if (command === 'on') {
    const put = await request('PUT', '/save?path=' + encodeURIComponent(FLAG_PATH), Buffer.from('1\n'));
    log(`PUT save:/${FLAG_PATH}: ${put.replace(/\s+/g, ' ').trim() || 'OK'}`);
    const commit = await request('POST', '/eval', Buffer.from(commitSaveLua(), 'utf8'));
    const commitText = commit.replace(/\s+/g, ' ').trim();
    log(commitText || '(no commit output)');
    result.put = put;
    result.commit = commitText;
    result.ok = /commit_rc=0x0\b/.test(commitText);
    if (!result.ok) {
      log('WARN: commit_rc was not 0x0; trace flag may not persist across a power cycle. See response above.');
    }
    log('Trace is now ON (flag save:/s2_trace_on.flag committed).');
    log('Launch with Button A (exploitA). Milestones are buffered in RAM during promotion');
    log('and flushed to save:/s2_prog.log only at a verified-safe end of run.');
    log('After the run reaches READY! or a safe stop, press Y for the HTTP server and run:');
    log(`  node tools/s2-trace.cjs read --host ${host}`);
    log('Note: a hard hang during promotion loses the RAM buffer (hard-power-off required).');
    return result;
  }

  if (command === 'off') {
    let delText = '';
    try {
      delText = await request('DELETE', '/delete?path=' + encodeURIComponent(FLAG_PATH), Buffer.alloc(0));
      log(`DELETE save:/${FLAG_PATH}: ${delText.replace(/\s+/g, ' ').trim() || 'OK'}`);
      result.deleted = true;
    } catch (err) {
      if (err && err.statusCode === 404) {
        log(`DELETE save:/${FLAG_PATH}: already absent`);
        result.deleted = false;
      } else {
        throw err;
      }
    }
    const commit = await request('POST', '/eval', Buffer.from(commitSaveLua(), 'utf8'));
    const commitText = commit.replace(/\s+/g, ' ').trim();
    log(commitText || '(no commit output)');
    result.delete = delText;
    result.commit = commitText;
    result.ok = /commit_rc=0x0\b/.test(commitText);
    if (!result.ok) {
      log('WARN: commit_rc was not 0x0; trace flag removal may not persist across a power cycle.');
    }
    log('Trace is now OFF (save:/s2_trace_on.flag removed and save committed).');
    log('save:/s2_prog.log is kept for inspection; a normal uploader run or the next `on` overwrites it.');
    return result;
  }

  if (command === 'read') {
    const raw = await request('POST', '/eval', Buffer.from(readTraceLua(), 'utf8'));
    result.raw = raw;
    const text = raw.replace(/\r\n/g, '\n').replace(/\n+$/, '');
    if (text.trim() === 'NO_TRACE_FILE') {
      result.ok = false;
      result.found = false;
      log('NO_TRACE_FILE: save:/s2_prog.log was not found (trace may not have been enabled for that run).');
      return result;
    }
    result.found = true;
    result.ok = true;
    result.text = text;
    if (opts.outFile) {
      fs.writeFileSync(opts.outFile, text + '\n');
      log(`Saved trace to ${opts.outFile}`);
    }
    log('--- save:/s2_prog.log ---');
    log(text);
    const summary = summarizeTrace(text);
    result.summary = summary;
    log('--- largest trace gaps ---');
    if (summary.summaryLines.length === 0) {
      log('(no timestamped trace lines found)');
    } else {
      for (const line of summary.summaryLines) log(line);
    }
    return result;
  }

  throw Error(`Unknown command: ${command}`);
}

async function main(argv = process.argv.slice(2)) {
  const args = parseArgs(argv);
  await runCommand(args.command, {
    host: args.host,
    port: args.port,
    outFile: args.outFile,
  });
}

module.exports = {
  FLAG_PATH,
  TRACE_SAVE_PATH,
  DEFAULT_PORT,
  validateHost,
  resolveHost,
  httpRequest,
  commitSaveLua,
  readTraceLua,
  summarizeTrace,
  parseArgs,
  runCommand,
  main,
};

if (require.main === module) {
  main().catch(err => {
    console.error('ERROR:', err.message);
    process.exitCode = 1;
  });
}
