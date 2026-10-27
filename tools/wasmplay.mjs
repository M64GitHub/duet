#!/usr/bin/env node
// wasmplay — examples/cplay.c's bounce over duet.wasm, from Node (node:wasi).
// The web player's engine, driven headlessly: put the song (and a .zon's
// song files) into THE FILE TABLE, open, build an engine, play, bounce
// s16 in `duet --render`'s 4096-frame chunks under its law (check ENDED
// before each chunk, write min(4096, cap - total)), the 44-byte header.
//
//   node tools/wasmplay.mjs [-s seconds] [-l loops] [-q 0|1|2] [-m 0|1] [-t subtune] [-e N] [-c frames] duet.wasm song out.wav
//
//   -s   the cap in seconds (600, --render's own)     -l   the loop law: -1 forever, 0 once, n
//   -q   reSID's sampling: 0 fast 1 interpolate 2 resample     -m   6581 (0) / 8580 (1)
//   -t   a subtune (SID-Wizard modules)     -e N   print the first N ring events to stderr
//   -c   frames per render call: 4096 (--render's, the default) or 128 (a worklet's quantum) — the speed knob
//   --stop N   duet_engine_stop at N seconds, rendering on to the cap: the last second's peak/rms says what a stop leaves
//
// tools/wasm-ab.sh runs this over the capi-ab eight against `duet --render`.
import { readFileSync, writeFileSync } from 'node:fs';
import { WASI } from 'node:wasi';
import path from 'node:path';

const args = process.argv.slice(2), pos = [];
let seconds = 600, loops = 0, quality = -1, model = -1, subtune = -1, nEvents = 0, chunk = 4096, stopAt = -1;
for (let i = 0; i < args.length; i++) {
  const a = args[i], v = args[i + 1];
  if (a === '-s') seconds = Number(v), i++;
  else if (a === '-l') loops = Number(v), i++;
  else if (a === '-q') quality = Number(v), i++;
  else if (a === '-m') model = Number(v), i++;
  else if (a === '-t') subtune = Number(v), i++;
  else if (a === '-e') nEvents = Number(v), i++;
  else if (a === '-c') chunk = Number(v), i++; // frames per render call (4096 = --render's; 128 = a worklet's quantum) — a timing knob; the bytes are --render's for every song only at 4096 (docs/dev/libduet.md § Rendering: three known cases differ at other sizes)
  else if (a === '--stop') stopAt = Number(v), i++; // duet_engine_stop at N seconds, then keep rendering to the cap: the wav shows what a stop leaves (s136e)
  else pos.push(a);
}
if (pos.length !== 3) {
  console.error('usage: node tools/wasmplay.mjs [-s seconds] [-l loops] [-q 0|1|2] [-m 0|1] [-t subtune] [-e N] [-c frames] duet.wasm song out.wav');
  process.exit(2);
}
const [wasmPath, songPath, outPath] = pos;

const wasi = new WASI({ version: 'preview1', args: [], env: {}, returnOnExit: true });
const mod = await WebAssembly.compile(readFileSync(wasmPath));
const inst = await WebAssembly.instantiate(mod, wasi.getImportObject());
wasi.initialize(inst); // the reactor's _initialize
const E = inst.exports;
const mem = () => new Uint8Array(E.memory.buffer); // re-fetch after any growth
const enc = new TextEncoder(), dec = new TextDecoder();
const cstr = (p) => { const m = mem(); let e = p; while (m[e]) e++; return dec.decode(m.subarray(p, e)); };

function put(name, bytes) {
  const p = E.duet_wasm_alloc(bytes.length); mem().set(bytes, p);
  const nb = enc.encode(name); const np = E.duet_wasm_alloc(nb.length); mem().set(nb, np);
  const rc = E.duet_wasm_put(np, nb.length, p, bytes.length);
  E.duet_wasm_free(np, nb.length);
  if (rc !== 0) throw new Error('the file table refused ' + name);
}
// the song, and a .zon's song files by the .zon's spelling, read against its folder
const dir = path.dirname(songPath), base = path.basename(songPath);
const main = readFileSync(songPath);
put(base, main);
if (base.endsWith('.zon')) {
  for (const m of main.toString('latin1').matchAll(/\.(it|swm)\s*=\s*"([^"]+)"/g)) {
    const rel = m[2];
    try { put(rel, readFileSync(path.join(dir, rel))); } catch { console.error(`wasmplay: cannot read ${path.join(dir, rel)}`); }
  }
}
const nb = enc.encode(base); const np = E.duet_wasm_alloc(nb.length); mem().set(nb, np);
const tOpen = performance.now();
const song = E.duet_wasm_open(np, nb.length);
const openMs = performance.now() - tOpen;
E.duet_wasm_free(np, nb.length);
if (!song) {
  const ep = E.duet_wasm_error();
  const code = new DataView(E.memory.buffer).getInt32(ep, true), msg = cstr(ep + 4);
  console.error(`wasmplay: ${songPath}: ${cstr(E.duet_error_string(code))}${msg ? ' - ' + msg : ''}`);
  process.exit(1);
}
E.duet_wasm_clear();
if (model >= 0) E.duet_song_set_sid_model(song, model);
if (quality >= 0) E.duet_song_set_sid_quality(song, quality);
if (subtune >= 0 && E.duet_song_select_subtune(song, subtune) !== 0)
  console.error(`wasmplay: no subtune ${subtune} (the module has ${E.duet_song_num_subtunes(song)})`);

const rate = 48000;
const opts = E.duet_wasm_alloc(8); new DataView(E.memory.buffer).setInt32(opts, loops, true); new DataView(E.memory.buffer).setInt32(opts + 4, 0, true);
const tBuild = performance.now();
const eng = E.duet_engine_new(song, rate, opts);
const buildMs = performance.now() - tBuild;
if (!eng) { console.error('wasmplay: could not build the engine'); process.exit(1); }
console.log(`${cstr(E.duet_song_title(song))}  (${cstr(E.duet_song_author(song))})`);
console.log(`  libduet ${cstr(E.duet_version())} wasm  ·  ${E.duet_song_num_channels(song)} channels  ${E.duet_song_num_orders(song)} orders  ${E.duet_song_num_patterns(song)} patterns  ${E.duet_song_num_chips(song)} chips  ${E.duet_song_num_markers(song)} marker(s)`);
console.log(`  opened in ${openMs.toFixed(0)} ms, the engine built in ${buildMs.toFixed(0)} ms (${E.duet_song_num_chips(song)} chips at quality ${E.duet_song_sid_quality(song)})`);

E.duet_engine_play(eng);
const CH = chunk, cap = Math.floor(seconds * rate);
const buf = E.duet_wasm_alloc(CH * 4), ev = E.duet_wasm_alloc(24);
const KIND = ['ROW', 'ORDER', 'PATTERN_LOOP', 'SONG_LOOP', 'SONG_END', 'NOTE_ON', 'NOTE_OFF', 'EFFECT', 'VOLCOL', 'MARKER'];
const DIALECT = ['IT', 'SD', 'DUST', 'DUSK', 'SW'];
const chunks = []; let total = 0, printed = 0;
const t0 = performance.now();
let stopped = false;
while (total < cap) {
  if (stopAt >= 0 && !stopped && total >= stopAt * rate) { E.duet_engine_stop(eng); stopped = true; }
  const n = E.duet_engine_render_s16(eng, buf, CH);
  if (n === 0) break;
  const take = Math.min(CH, cap - total);
  chunks.push(Buffer.from(mem().subarray(buf, buf + take * 4)));
  total += take;
  while (printed < nEvents && E.duet_engine_next_event(eng, ev)) {
    const v = new DataView(E.memory.buffer, ev, 24);
    console.error(`  ${String(v.getBigUint64(0, true)).padStart(8)} ${KIND[v.getUint8(8)].padEnd(12)} ${DIALECT[v.getUint8(9)].padEnd(4)} ch ${String(v.getUint8(10)).padStart(2)} tick ${v.getUint8(11)}  order ${v.getUint16(12, true)} pattern ${v.getUint16(14, true)} row ${v.getUint16(16, true)}  a ${v.getUint8(18)} b ${v.getUint8(19)} c ${v.getUint8(20)}`);
    printed++;
  }
}
const dt = (performance.now() - t0) / 1000;
if (stopAt >= 0) { // what the last second holds after the stop: peak and rms of the wav's tail
  const tail = Buffer.concat(chunks.slice(-Math.ceil(rate / CH))); let peak = 0, acc = 0, n = 0;
  for (let i = 0; i + 1 < tail.length; i += 2) { const v = tail.readInt16LE(i) / 32768; peak = Math.max(peak, Math.abs(v)); acc += v * v; n++; }
  console.log(`  stopped at ${stopAt} s; the last second: peak ${peak.toFixed(4)}  rms ${Math.sqrt(acc / Math.max(1, n)).toFixed(4)}`);
}
const h = Buffer.alloc(44);
h.write('RIFF', 0); h.writeUInt32LE(36 + total * 4, 4); h.write('WAVEfmt ', 8);
h.writeUInt32LE(16, 16); h.writeUInt16LE(1, 20); h.writeUInt16LE(2, 22);
h.writeUInt32LE(rate, 24); h.writeUInt32LE(rate * 4, 28); h.writeUInt16LE(4, 32); h.writeUInt16LE(16, 34);
h.write('data', 36); h.writeUInt32LE(total * 4, 40);
writeFileSync(outPath, Buffer.concat([h, ...chunks]));
console.log(`${outPath}: ${total} frames (${(total / rate).toFixed(2)} s)  rendered in ${dt.toFixed(2)} s = ${(total / rate / dt).toFixed(1)}x real time`);
E.duet_engine_free(eng);
E.duet_song_free(song);
