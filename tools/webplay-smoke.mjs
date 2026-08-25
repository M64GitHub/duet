#!/usr/bin/env node
// webplay-smoke — THE WEB PLAYER's headless check (XXII.d, s136): serve
// zig-out/web on loopback, open the page in headless Chrome with
// ?autotest=N, collect the console and every exception over the DevTools
// protocol, and read the SELFTEST line the page writes after N ms — the
// wasm compiled, the worklet up, a gallery song opened, frames rendered,
// ring events drawn. Node's own WebSocket (>= 22) is the client.
//
//   node tools/webplay-smoke.mjs [--song swm/congabeat.swm | --files a.zon,a.it] [--seconds 8] [--shot page.png]
//
// Chrome is /Applications/Google Chrome.app's on macOS, `google-chrome`
// elsewhere; CHROME=/path overrides. Prints "WEBPLAY OK" and exits 0.
import { spawn } from 'node:child_process';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';

const args = process.argv.slice(2);
let song = '', seconds = 8, shot = '', files = '', win = '1280,860';
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--song') song = args[++i];
  else if (args[i] === '--seconds') seconds = Number(args[++i]);
  else if (args[i] === '--shot') shot = args[++i]; // a PNG of the page at the end: the only way to SEE it headlessly
  else if (args[i] === '--files') files = args[++i]; // comma-separated paths handed to the page's file input — the drop's road, with your own files
  else if (args[i] === '--window') win = args[++i].replace('x', ','); // WxH: the browser window (the page scales to it)
}
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const WEB = path.join(ROOT, 'zig-out', 'web');
if (!fs.existsSync(path.join(WEB, 'duet.wasm'))) { console.error('webplay-smoke: zig-out/web/duet.wasm missing - run zig build wasm'); process.exit(2); }
const CHROME = process.env.CHROME || (process.platform === 'darwin' ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'google-chrome');
const PORT = 8765 + Math.floor(Math.random() * 100), DBG = 9222 + Math.floor(Math.random() * 100);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// loopback ONLY: bound to every interface, macOS asks for "local network access"
const srv = spawn('python3', ['-m', 'http.server', '-b', '127.0.0.1', '-d', WEB, String(PORT)], { stdio: 'ignore' });
const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'duet-smoke-'));
const chrome = spawn(CHROME, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-gpu', `--user-data-dir=${profile}`,
  '--autoplay-policy=no-user-gesture-required', `--window-size=${win}`, '--hide-scrollbars', `--remote-debugging-port=${DBG}`, 'about:blank',
], { stdio: 'ignore' });
process.on('exit', () => {
  chrome.kill(); srv.kill();
  try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); } catch { /* Chrome still writing its profile: a stray tmp dir is harmless */ }
});

let targets = null;
for (let i = 0; i < 60 && !targets; i++) {
  await sleep(250);
  try { targets = await (await fetch(`http://127.0.0.1:${DBG}/json`)).json(); } catch { /* not up yet */ }
}
if (!targets) { console.error('webplay-smoke: Chrome did not come up (CHROME=' + CHROME + ')'); process.exit(2); }
const page = targets.find((t) => t.type === 'page');
const ws = new WebSocket(page.webSocketDebuggerUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let id = 0;
const waiting = new Map(), logs = [], errors = [];
// the worklet is its own target: auto-attach so its console and exceptions arrive too
ws.onmessage = (e) => {
  const m = JSON.parse(e.data), tag = m.sessionId ? '[worklet] ' : '';
  if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m.result); waiting.delete(m.id); }
  else if (m.method === 'Target.attachedToTarget') { const sid = m.params.sessionId; for (const method of ['Runtime.enable', 'Log.enable']) ws.send(JSON.stringify({ id: ++id, sessionId: sid, method, params: {} })); if (m.params.waitingForDebugger) ws.send(JSON.stringify({ id: ++id, sessionId: sid, method: 'Runtime.runIfWaitingForDebugger', params: {} })); }
  else if (m.method === 'Runtime.consoleAPICalled') logs.push(tag + m.params.args.map((a) => a.value ?? a.description ?? '').join(' '));
  else if (m.method === 'Runtime.exceptionThrown') errors.push(tag + (m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text));
  else if (m.method === 'Log.entryAdded' && m.params.entry.level === 'error') errors.push(tag + m.params.entry.text + (m.params.entry.url ? ' <' + m.params.entry.url + '>' : ''));
};
const call = (method, params = {}) => new Promise((res) => { const i = ++id; waiting.set(i, res); ws.send(JSON.stringify({ id: i, method, params })); });
await call('Runtime.enable'); await call('Log.enable'); await call('Page.enable');
await call('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: false, flatten: true });
const url = `http://127.0.0.1:${PORT}/?autotest=${seconds * 1000}${song ? '&song=' + encodeURIComponent(song) : ''}`;
await call('Page.navigate', { url });
if (files) { // the file input's road (what a drop does): the page opens them and plays
  await sleep(2500);
  const doc = await call('DOM.getDocument', { depth: 1 });
  const input = await call('DOM.querySelector', { nodeId: doc.root.nodeId, selector: '#files' });
  await call('DOM.setFileInputFiles', { nodeId: input.nodeId, files: files.split(',').map((f) => path.resolve(f)) });
}
await sleep(seconds * 1000 + 3000);
const r = await call('Runtime.evaluate', {
  expression: "document.getElementById('selftest').textContent + '\\nstatus: ' + document.getElementById('status').textContent + '\\nstate: ' + (window.duet ? JSON.stringify({ ctx: window.duet.ctx && window.duet.ctx.state, ready: window.duet.ready, stage: window.duet.stage, lastError: window.duet.lastError, node: !!window.duet.node, frames: window.duet.frames, events: window.duet.eventsSeen }) : 'no window.duet')",
  returnByValue: true,
});
const text = r?.result?.value || '(no result)';
console.log(text);
if (shot) { const png = await call('Page.captureScreenshot', { format: 'png' }); if (png?.data) { fs.writeFileSync(shot, Buffer.from(png.data, 'base64')); console.log('shot:', shot); } }
for (const l of logs) if (!l.startsWith('SELFTEST')) console.log('console:', l);
for (const e of errors) console.log('ERROR:', e);
ws.close();
const ok = /^SELFTEST ok/.test(text) && errors.length === 0;
console.log(ok ? 'WEBPLAY OK' : 'WEBPLAY FAIL');
process.exit(ok ? 0 : 1);
