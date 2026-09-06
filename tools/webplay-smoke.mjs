#!/usr/bin/env node
// webplay-smoke — THE WEB PLAYER's headless check (XXII.d, s136): serve
// zig-out/web on loopback, open the page in headless Chrome with
// ?autotest=N, collect the console and every exception over the DevTools
// protocol, and read the SELFTEST line the page writes after N ms — the
// wasm compiled, the worklet up, a gallery song opened, frames rendered,
// ring events drawn. Node's own WebSocket (>= 22) is the client.
//
//   node tools/webplay-smoke.mjs [--song swm/congabeat.swm | --files a.zon,a.it |
//                                 --folder DIR] [--seconds 8] [--shot page.png]
//                                [--keys "f ArrowDown Enter"] [--click "#b-view"] [--web DIR]
//                                [--page embed.html] [--path duet]
//
// --web serves a directory other than zig-out/web: a check's build goes to
// `zig build wasm --prefix DIR`, never into zig-out/web while m64's own
// `zig build serve` is up (GOTCHAS § THE WEB PLAYER). --page opens another
// page of the directory (embed.html, THE DIST's thirty-line proof, writes the
// same SELFTEST line); --path serves the directory UNDER a sub-path, the way
// m64github.github.io/duet/ does, so every relative URL in the page is proven
// from there (XXIII.e).
//
// Chrome is /Applications/Google Chrome.app's on macOS, `google-chrome`
// elsewhere; CHROME=/path overrides. Prints "WEBPLAY OK" and exits 0.
import { spawn } from 'node:child_process';
import path from 'node:path';
import fs from 'node:fs';
import os from 'node:os';

const args = process.argv.slice(2);
let song = '', seconds = 8, shot = '', files = '', win = '1280,860', folder = '', web = '', keys = '', clicks = '', pageFile = '', subpath = '';
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--song') song = args[++i];
  else if (args[i] === '--seconds') seconds = Number(args[++i]);
  else if (args[i] === '--shot') shot = args[++i]; // a PNG of the page at the end: the only way to SEE it headlessly
  else if (args[i] === '--files') files = args[++i]; // comma-separated paths handed to the page's file input — the drop's road, with your own files
  else if (args[i] === '--folder') folder = args[++i]; // a DIRECTORY handed to the page's folder input — XXIII.a's road
  else if (args[i] === '--web') web = args[++i]; // the directory to serve (default zig-out/web)
  else if (args[i] === '--keys') keys = args[++i]; // space-separated keys sent to the page: f ArrowDown Enter Escape Space l …
  else if (args[i] === '--click') clicks = args[++i]; // space-separated CSS selectors CLICKED with a real mouse: "#b-view" "#b-loop" …
  else if (args[i] === '--window') win = args[++i].replace('x', ','); // WxH: the browser window (the page scales to it)
  else if (args[i] === '--page') pageFile = args[++i]; // another page of the web dir: embed.html
  else if (args[i] === '--path') subpath = args[++i].replace(/^\/+|\/+$/g, ''); // serve the dir under /NAME/ — the deploy's shape
}
const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const WEB = web ? path.resolve(web) : path.join(ROOT, 'zig-out', 'web');
if (!fs.existsSync(path.join(WEB, 'duet.wasm'))) { console.error(`webplay-smoke: ${path.join(WEB, 'duet.wasm')} missing - run zig build wasm`); process.exit(2); }
const CHROME = process.env.CHROME || (process.platform === 'darwin' ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'google-chrome');
const PORT = 8765 + Math.floor(Math.random() * 100), DBG = 9222 + Math.floor(Math.random() * 100);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// loopback ONLY: bound to every interface, macOS asks for "local network access".
// --path: a scratch root with ONE entry, a symlink to the web dir under that name,
// so the page is fetched from /NAME/ and every relative URL has to hold from there
let SERVE = WEB;
if (subpath) { SERVE = fs.mkdtempSync(path.join(os.tmpdir(), 'duet-smoke-root-')); fs.mkdirSync(path.join(SERVE, path.dirname(subpath)), { recursive: true }); fs.symlinkSync(WEB, path.join(SERVE, subpath)); }
const srv = spawn('python3', ['-m', 'http.server', '-b', '127.0.0.1', '-d', SERVE, String(PORT)], { stdio: 'ignore' });
const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'duet-smoke-'));
const chrome = spawn(CHROME, [
  '--headless=new', '--no-first-run', '--no-default-browser-check', '--disable-gpu', `--user-data-dir=${profile}`,
  '--autoplay-policy=no-user-gesture-required', `--window-size=${win}`, '--hide-scrollbars', `--remote-debugging-port=${DBG}`, 'about:blank',
], { stdio: 'ignore' });
process.on('exit', () => {
  chrome.kill(); srv.kill();
  try { fs.rmSync(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }); } catch { /* Chrome still writing its profile: a stray tmp dir is harmless */ }
  if (subpath) { try { fs.rmSync(SERVE, { recursive: true, force: true }); } catch { /* the symlink root */ } }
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
const url = `http://127.0.0.1:${PORT}/${subpath ? subpath + '/' : ''}${pageFile}?autotest=${seconds * 1000}${song ? '&song=' + encodeURIComponent(song) : ''}`;
console.log('page:', url);
await call('Page.navigate', { url });
if (files || folder) { // the input roads: #files is what a drop does, #folder is XXIII.a's whole folder
  await sleep(2500);
  const doc = await call('DOM.getDocument', { depth: 1 });
  const sel = folder ? '#folder' : '#files';
  const input = await call('DOM.querySelector', { nodeId: doc.root.nodeId, selector: sel });
  let paths = files ? files.split(',').map((f) => path.resolve(f)) : [path.resolve(folder)];
  await call('DOM.setFileInputFiles', { nodeId: input.nodeId, files: paths });
  // CDP may refuse a directory: hand it the files instead (the page reads a
  // flat listing then — webkitRelativePath is empty and the names are bare)
  if (folder) {
    const probe = await call('Runtime.evaluate', { expression: "document.getElementById('folder').files.length", returnByValue: true });
    if (!probe?.result?.value) {
      paths = fs.readdirSync(path.resolve(folder), { recursive: true, withFileTypes: true })
        .filter((d) => d.isFile() && /\.(it|swm|sws|swt|swq|zon|swi)$/i.test(d.name))
        .map((d) => path.join(d.parentPath || d.path, d.name));
      console.log('folder: CDP refused the directory; handed it', paths.length, 'files');
      await call('DOM.setFileInputFiles', { nodeId: input.nodeId, files: paths });
    }
  }
}
if (keys) { // REAL key events through the browser, the only honest test of a keyboard road
  const VK = { Enter: 13, Escape: 27, ArrowUp: 38, ArrowDown: 40, ArrowLeft: 37, ArrowRight: 39, Space: 32 };
  if (!files && !folder) await sleep(3000);
  for (const k of keys.split(/\s+/).filter(Boolean)) {
    const code = VK[k];
    const p = code
      ? { key: k === 'Space' ? ' ' : k, code: k, windowsVirtualKeyCode: code, nativeVirtualKeyCode: code }
      : { key: k, text: k, unmodifiedText: k, code: 'Key' + k.toUpperCase(), windowsVirtualKeyCode: k.toUpperCase().charCodeAt(0), nativeVirtualKeyCode: k.toUpperCase().charCodeAt(0) };
    await call('Input.dispatchKeyEvent', Object.assign({ type: code ? 'rawKeyDown' : 'keyDown' }, p));
    await call('Input.dispatchKeyEvent', Object.assign({ type: 'keyUp' }, p));
    await sleep(150);
  }
}
if (clicks) { // A REAL MOUSE, at the element's own centre — the only honest
  // test of a click road (s138: [VIEW GRID] shipped with the key bound and
  // no listener on the button, which no assertion on the page could see)
  if (!keys && !files && !folder) await sleep(3000);
  for (const sel of clicks.split(/\s+/).filter(Boolean)) {
    const box = await call('Runtime.evaluate', {
      expression: `(() => { const e = document.querySelector(${JSON.stringify(sel)}); if (!e) return null; const r = e.getBoundingClientRect(); return { x: r.x + r.width / 2, y: r.y + r.height / 2 }; })()`,
      returnByValue: true,
    });
    const at = box?.result?.value;
    if (!at) { console.log('click: no element for', sel); continue; }
    for (const type of ['mousePressed', 'mouseReleased'])
      await call('Input.dispatchMouseEvent', { type, x: at.x, y: at.y, button: 'left', clickCount: 1 });
    await sleep(150);
  }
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
