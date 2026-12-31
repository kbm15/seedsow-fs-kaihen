#!/usr/bin/env node
'use strict';

// Test suite for tools/s2-trace.cjs — plain node, no dependencies, loopback only.
// Run: env -u NS2_CONSOLE -u NS2_HOST node tests/test_s2_trace_tool.cjs

const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');

const TOOL_PATH = path.resolve(__dirname, '..', 'tools', 's2-trace.cjs');
const tool = require(TOOL_PATH);

const LOOPBACK = '127.0.0.1';
const TMP_DIR = fs.mkdtempSync(path.join(os.tmpdir(), 's2-trace-test-'));

let passed = 0;
function ok(name) {
  passed++;
  console.log(`PASS ${name}`);
}

function section(name) {
  console.log(`\n# ${name}`);
}

// ---------------------------------------------------------------------------
// Mock HTTP server
// ---------------------------------------------------------------------------

const state = {
  files: new Map(),
  requests: [], // ordered {method, url, bodyText}
  evalBodies: [], // all POST /eval bodies
  traceResponse: '',
  commitResponse: 'commit_rc=0x0\n',
  deleteStatus: 404, // status when deleting an absent file
  unknownEvalResponse: 'UNKNOWN_EVAL\n',
};

function resetState() {
  state.files.clear();
  state.requests.length = 0;
  state.evalBodies.length = 0;
  state.traceResponse = '';
  state.commitResponse = 'commit_rc=0x0\n';
  state.deleteStatus = 404;
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const parts = [];
    req.on('data', p => parts.push(p));
    req.on('error', reject);
    req.on('end', () => resolve(Buffer.concat(parts)));
  });
}

function pathParam(url) {
  const q = url.indexOf('?');
  if (q === -1) return null;
  const params = new URLSearchParams(url.slice(q + 1));
  return params.get('path');
}

const server = http.createServer(async (req, res) => {
  try {
    // Safety: the mock server only accepts requests from loopback.
    const remote = req.socket.remoteAddress || '';
    if (remote !== LOOPBACK && remote !== '::ffff:127.0.0.1' && remote !== '::1') {
      res.writeHead(403, {'content-type': 'text/plain'});
      res.end('non-loopback rejected');
      return;
    }
    const body = await readBody(req);
    const bodyText = body.toString('utf8');
    state.requests.push({method: req.method, url: req.url, bodyText});

    const pathname = req.url.split('?')[0];
    const p = pathParam(req.url);

    if (req.method === 'PUT' && pathname === '/save') {
      if (p === null) {
        res.writeHead(400, {'content-type': 'text/plain'});
        res.end('missing path');
        return;
      }
      state.files.set(p, bodyText);
      res.writeHead(200, {'content-type': 'text/plain'});
      res.end('OK');
      return;
    }

    if (req.method === 'DELETE' && pathname === '/delete') {
      if (p === null) {
        res.writeHead(400, {'content-type': 'text/plain'});
        res.end('missing path');
        return;
      }
      if (state.files.has(p)) {
        state.files.delete(p);
        res.writeHead(200, {'content-type': 'text/plain'});
        res.end('OK');
      } else {
        res.writeHead(state.deleteStatus, {'content-type': 'text/plain'});
        res.end(state.deleteStatus === 404 ? 'Not Found' : 'OK');
      }
      return;
    }

    if (req.method === 'POST' && pathname === '/eval') {
      state.evalBodies.push(bodyText);
      let response;
      if (bodyText.includes('s2_prog.log')) {
        response = state.traceResponse;
      } else if (bodyText.includes('0x0a7f70') || bodyText.includes('commit_save')) {
        response = state.commitResponse;
      } else {
        response = state.unknownEvalResponse;
      }
      res.writeHead(200, {'content-type': 'text/plain'});
      res.end(response);
      return;
    }

    res.writeHead(404, {'content-type': 'text/plain'});
    res.end('Not Found');
  } catch (err) {
    res.writeHead(500, {'content-type': 'text/plain'});
    res.end(`mock error: ${err.message}`);
  }
});

let serverPort = null;

function makeCapture() {
  const lines = [];
  const log = (s) => { lines.push(String(s)); };
  return {lines, log};
}

function makeRequestWrapper() {
  return (method, pathname, body) => {
    // Safety: every test request must target loopback + the ephemeral test port.
    assert.strictEqual(LOOPBACK, '127.0.0.1');
    assert.ok(serverPort && serverPort > 0, 'server port must be assigned');
    return tool.httpRequest(LOOPBACK, serverPort, method, pathname, body);
  };
}

function requestsSince(startIndex) {
  return state.requests.slice(startIndex);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

async function testOn() {
  section('on');
  resetState();
  const {lines, log} = makeCapture();
  const result = await tool.runCommand('on', {
    host: LOOPBACK,
    port: serverPort,
    request: makeRequestWrapper(),
    log,
  });

  assert.strictEqual(state.requests.length, 2, 'on must send exactly 2 requests');
  assert.deepStrictEqual(
    state.requests.map(r => [r.method, r.url]),
    [
      ['PUT', `/save?path=${encodeURIComponent(tool.FLAG_PATH)}`],
      ['POST', '/eval'],
    ],
    'on request order must be PUT flag then POST /eval'
  );
  assert.strictEqual(state.requests[0].bodyText, '1\n', 'on PUT body must be "1\\n"');
  assert.ok(
    state.requests[1].bodyText.includes('0x0a7f70') ||
      state.requests[1].bodyText.includes('commit_save'),
    'on commit eval body must contain commit pattern'
  );
  assert.strictEqual(state.files.get(tool.FLAG_PATH), '1\n', 'flag must be stored in mock files');
  assert.strictEqual(result.ok, true, 'on result.ok must be true on commit_rc=0x0');
  assert.ok(lines.length > 0, 'on must log output');
  assert.ok(
    lines.some(l => l.includes('[S2_TRACE_REMOVE]') || l.includes('Trace is now ON')),
    'on log should announce trace ON'
  );
  ok('on: ordered PUT flag + POST commit, flag stored, ok=true');

  // Non-zero commit_rc -> ok false + warning, no throw.
  resetState();
  state.commitResponse = 'commit_rc=0x3\n';
  const cap2 = makeCapture();
  const res2 = await tool.runCommand('on', {
    host: LOOPBACK,
    port: serverPort,
    request: makeRequestWrapper(),
    log: cap2.log,
  });
  assert.strictEqual(res2.ok, false, 'on result.ok must be false on non-zero commit_rc');
  assert.ok(
    cap2.lines.some(l => l.includes('WARN')),
    'non-zero commit_rc must emit WARN log'
  );
  ok('on: non-zero commit_rc -> ok=false with WARN');
}

async function testOff() {
  section('off');
  resetState();
  state.files.set(tool.FLAG_PATH, '1\n');
  state.files.set('s2_prog.log', 'keep me\n');
  const {lines, log} = makeCapture();

  const result = await tool.runCommand('off', {
    host: LOOPBACK,
    port: serverPort,
    request: makeRequestWrapper(),
    log,
  });

  assert.strictEqual(state.requests.length, 2, 'off must send exactly 2 requests');
  assert.deepStrictEqual(
    state.requests.map(r => [r.method, r.url]),
    [
      ['DELETE', `/delete?path=${encodeURIComponent(tool.FLAG_PATH)}`],
      ['POST', '/eval'],
    ],
    'off request order must be DELETE flag then POST /eval'
  );
  assert.ok(
    state.requests[1].bodyText.includes('0x0a7f70') ||
      state.requests[1].bodyText.includes('commit_save'),
    'off commit eval body must contain commit pattern'
  );
  assert.strictEqual(state.files.has(tool.FLAG_PATH), false, 'flag must be removed');
  assert.strictEqual(state.files.get('s2_prog.log'), 'keep me\n', 's2_prog.log must be preserved');
  assert.ok(
    state.requests.every(r => !r.url.includes('s2_prog.log') && !r.bodyText.includes('s2_prog.log')),
    'off must never mention s2_prog.log in any request'
  );
  assert.ok(
    state.requests.every(r => r.method !== 'DELETE' || !r.url.includes('s2_prog.log')),
    'off must never send DELETE for s2_prog.log'
  );
  assert.strictEqual(result.ok, true, 'off result.ok must be true');
  assert.ok(lines.length > 0, 'off must log output');
  ok('off: DELETE flag + POST commit, flag removed, s2_prog.log untouched');

  // Flag absent -> server returns 404; must be tolerated, still commits, no throw.
  resetState();
  const cap2 = makeCapture();
  let res2;
  await assert.doesNotReject(async () => {
    res2 = await tool.runCommand('off', {
      host: LOOPBACK,
      port: serverPort,
      request: makeRequestWrapper(),
      log: cap2.log,
    });
  }, 'off must tolerate 404 on DELETE');
  assert.strictEqual(state.requests.length, 2, 'off (absent) must still send DELETE + commit');
  assert.strictEqual(state.requests[0].method, 'DELETE');
  assert.strictEqual(state.requests[1].method, 'POST');
  assert.strictEqual(state.requests[1].url, '/eval');
  assert.strictEqual(res2.ok, true, 'off (absent) result.ok must be true');
  assert.strictEqual(res2.deleted, false, 'off (absent) result.deleted must be false');
  assert.ok(
    cap2.lines.some(l => l.includes('already absent')),
    'off (absent) should log "already absent"'
  );
  ok('off: 404 on DELETE tolerated, commit still sent, no throw');
}

async function testRead() {
  section('read');
  resetState();
  const sampleTrace =
    '0.0 TRACE BEGIN /s2_prog.log\n' +
    '12.5 P plans=1\n' +
    '30.0 P period ok\n' +
    '130.0 W cache-address-1:1:1\n' +
    '145.5 META anchor ok\n' +
    '200.0 C open\n';
  state.traceResponse = sampleTrace;
  state.files.set(tool.FLAG_PATH, '1\n'); // pre-existing files must not be touched

  const outFile = path.join(TMP_DIR, 'trace-out.log');
  const {lines, log} = makeCapture();
  const result = await tool.runCommand('read', {
    host: LOOPBACK,
    port: serverPort,
    request: makeRequestWrapper(),
    log,
    outFile,
  });

  assert.strictEqual(state.requests.length, 1, 'read must send exactly ONE request');
  assert.strictEqual(state.requests[0].method, 'POST');
  assert.strictEqual(state.requests[0].url, '/eval');
  assert.ok(
    state.requests.every(r => r.method !== 'PUT' && r.method !== 'DELETE'),
    'read must not send PUT or DELETE'
  );
  assert.ok(
    !state.requests[0].bodyText.includes('0x0a7f70') &&
      !state.requests[0].bodyText.includes('commit_save'),
    'read eval body must not contain commit pattern'
  );
  assert.ok(
    state.requests[0].bodyText.includes('s2_prog.log'),
    'read eval body must target s2_prog.log'
  );
  assert.strictEqual(state.files.get(tool.FLAG_PATH), '1\n', 'read must not modify flag');

  assert.strictEqual(result.ok, true, 'read result.ok should be true');
  assert.strictEqual(result.found, true, 'read result.found must be true');
  assert.ok(result.text.includes('130.0 W cache-address-1:1:1'), 'result.text must include trace');
  assert.ok(result.summary, 'read must attach summary');
  assert.ok(result.summary.gaps.length > 0, 'summary must have gaps');
  assert.strictEqual(
    Number(result.summary.gaps[0].gap.toFixed(1)),
    100.0,
    'top gap must be 100.0 ms (30.0 -> 130.0)'
  );
  assert.equal(result.summary.gaps[0].from.t, 30.0);
  assert.equal(result.summary.gaps[0].to.t, 130.0);
  assert.ok(
    result.summary.summaryLines[0].includes('100.0 ms') &&
      result.summary.summaryLines[0].includes('30.0 -> 130.0'),
    'top summary line must show 100.0 ms 30.0 -> 130.0'
  );

  const allOut = lines.join('\n');
  assert.ok(allOut.includes('--- save:/s2_prog.log ---'), 'output must include trace header');
  assert.ok(allOut.includes('130.0 W cache-address-1:1:1'), 'output must include trace body');
  assert.ok(allOut.includes('--- largest trace gaps ---'), 'output must include gap header');
  assert.ok(allOut.includes('100.0 ms'), 'output must include top gap');

  const written = fs.readFileSync(outFile, 'utf8');
  assert.strictEqual(written, result.text + '\n', 'outFile must contain trace text plus newline');
  ok('read: single POST eval, no PUT/DELETE/commit, top gap 100.0 ms, output + outFile');

  // NO_TRACE_FILE handling.
  resetState();
  state.traceResponse = 'NO_TRACE_FILE\n';
  const cap2 = makeCapture();
  const res2 = await tool.runCommand('read', {
    host: LOOPBACK,
    port: serverPort,
    request: makeRequestWrapper(),
    log: cap2.log,
  });
  assert.strictEqual(state.requests.length, 1, 'read NO_TRACE_FILE sends one request');
  assert.strictEqual(res2.found, false, 'NO_TRACE_FILE -> found=false');
  assert.strictEqual(res2.ok, false, 'NO_TRACE_FILE -> ok=false');
  assert.ok(
    cap2.lines.some(l => l.includes('NO_TRACE_FILE')),
    'NO_TRACE_FILE must be logged'
  );
  ok('read: NO_TRACE_FILE -> found=false, no throw');
}

async function testSummarizeTrace() {
  section('summarizeTrace');
  const text = [
    '0.0 A first',
    '5.0 B second',
    '20.0 C third',
    '50.0 D fourth',
    '55.0 E fifth',
  ].join('\n');
  const full = tool.summarizeTrace(text, 10);
  assert.strictEqual(full.points.length, 5, 'must parse 5 points');
  assert.deepStrictEqual(
    full.gaps.map(g => g.gap),
    [30, 15, 5, 5],
    'gaps must be sorted descending'
  );
  assert.equal(full.gaps[0].from.t, 20);
  assert.equal(full.gaps[0].to.t, 50);
  assert.equal(full.gaps[0].from.tag, 'C');
  assert.equal(full.gaps[0].to.msg, 'fourth');

  const top2 = tool.summarizeTrace(text, 2);
  assert.strictEqual(top2.gaps.length, 2, 'topN must limit gaps');
  assert.strictEqual(top2.summaryLines.length, 2, 'topN must limit summary lines');
  assert.deepStrictEqual(top2.gaps.map(g => g.gap), [30, 15]);

  const none = tool.summarizeTrace('no timestamps here\n\n', 10);
  assert.strictEqual(none.points.length, 0);
  assert.strictEqual(none.gaps.length, 0);
  assert.strictEqual(none.summaryLines.length, 0);

  const crlf = tool.summarizeTrace('0.0 A x\r\n2.0 B y\r\n', 10);
  assert.strictEqual(crlf.gaps.length, 1);
  assert.equal(crlf.gaps[0].gap, 2);
  ok('summarizeTrace: descending gap order, topN limit, empty/crlf handling');
}

async function testParseArgs() {
  section('parseArgs');
  const a = tool.parseArgs(['on', '--host', '127.0.0.1', '--port', '9090', '--out', '/tmp/opencode/x.log']);
  assert.deepStrictEqual(a, {
    command: 'on',
    host: '127.0.0.1',
    port: 9090,
    outFile: '/tmp/opencode/x.log',
  });

  const b = tool.parseArgs(['read', '--ip', '10.0.0.2']);
  assert.strictEqual(b.command, 'read');
  assert.strictEqual(b.host, '10.0.0.2');
  assert.strictEqual(b.port, tool.DEFAULT_PORT);

  const c = tool.parseArgs(['off']);
  assert.strictEqual(c.command, 'off');
  assert.strictEqual(c.host, null);
  assert.strictEqual(c.port, tool.DEFAULT_PORT);
  assert.strictEqual(c.outFile, null);

  const d = tool.parseArgs(['--host', '10.0.0.2', 'read', '--out', 'foo.txt']);
  assert.strictEqual(d.command, 'read');
  assert.strictEqual(d.host, '10.0.0.2');
  assert.strictEqual(d.outFile, 'foo.txt');

  assert.throws(() => tool.parseArgs(['bogus']), /Usage:/, 'invalid command must throw');
  assert.throws(() => tool.parseArgs([]), /Usage:/, 'missing command must throw');
  assert.throws(() => tool.parseArgs(['read', '--port', '0']), /Invalid --port/, 'port 0 must throw');
  assert.throws(() => tool.parseArgs(['read', '--port', 'abc']), /Invalid --port/, 'non-numeric port must throw');
  assert.throws(() => tool.parseArgs(['read', '--host']), /requires a value/, 'missing host value must throw');
  assert.throws(() => tool.parseArgs(['read', '--out']), /requires a local file path/, 'missing out value must throw');
  assert.throws(() => tool.parseArgs(['read', '--wat']), /Unknown argument/, 'unknown flag must throw');
  ok('parseArgs: command/host/port/out parsing and invalid input errors');
}

async function testExportsAndSafety() {
  section('exports & safety');
  for (const name of [
    'FLAG_PATH', 'TRACE_SAVE_PATH', 'DEFAULT_PORT', 'validateHost', 'resolveHost',
    'httpRequest', 'commitSaveLua', 'readTraceLua', 'summarizeTrace', 'parseArgs',
    'runCommand', 'main',
  ]) {
    assert.ok(name in tool, `tool must export ${name}`);
  }
  assert.strictEqual(tool.FLAG_PATH, 's2_trace_on.flag');
  assert.strictEqual(tool.TRACE_SAVE_PATH, 'save:/s2_prog.log');
  assert.strictEqual(tool.DEFAULT_PORT, 8080);
  assert.strictEqual(LOOPBACK, '127.0.0.1');
  assert.ok(Number.isInteger(serverPort) && serverPort > 0 && serverPort <= 65535);
  ok('exports present, constants match contract, loopback ephemeral port in use');
}

// ---------------------------------------------------------------------------
// Runner
// ---------------------------------------------------------------------------

async function main() {
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, LOOPBACK, () => {
      const addr = server.address();
      serverPort = typeof addr === 'object' && addr ? addr.port : null;
      resolve();
    });
  });
  assert.ok(serverPort > 0, 'failed to bind mock server');

  try {
    await testExportsAndSafety();
    await testOn();
    await testOff();
    await testRead();
    await testSummarizeTrace();
    await testParseArgs();
  } finally {
    await new Promise(resolve => server.close(resolve));
    try { fs.rmSync(TMP_DIR, {recursive: true, force: true}); } catch { /* ignore */ }
  }

  console.log(`\nALL TESTS PASSED (${passed})`);
}

main().catch(err => {
  console.error('\nTEST FAILURE:', err && err.stack ? err.stack : err);
  process.exitCode = 1;
  try { server.close(); } catch { /* ignore */ }
  try { fs.rmSync(TMP_DIR, {recursive: true, force: true}); } catch { /* ignore */ }
});
