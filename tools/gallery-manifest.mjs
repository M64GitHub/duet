#!/usr/bin/env node
// gallery-manifest — THE GALLERY's manifest, written from the files
// themselves (XXIII.b, s137). `gallery/` is a product, not a fixture: the
// songs the web player ships, each with who made it, under what licence, and
// where it came from. Seventy of them are Hermit's SID-Wizard examples, and
// nobody types seventy titles by hand — a module says its own AUTHOR:TITLE in
// its header, an .it says its title at offset 4, a project says its `.name`.
// What a file cannot say (the licence, the source, a word about what it is)
// lives in the tables below and is edited HERE, not in the .json.
//
//   node tools/gallery-manifest.mjs            # write gallery/songs.json
//   node tools/gallery-manifest.mjs --check    # fail if it is out of date (the wrap runs this)
//   node tools/gallery-manifest.mjs --verify   # open and play EVERY gallery file
//                                              #   through zig-out/web/duet.wasm (tools/wasmplay.mjs)
//   node tools/gallery-manifest.mjs --local    # THE LOCAL GALLERY (s145): write local/songs.json
//                                              #   from local/**, the git-ignored twin of gallery/
//                                              #   (its README says what it is); `zig build
//                                              #   wasm-local` installs both, tools/web-local.py
//                                              #   merges the two lists
//
// `zig build wasm` installs gallery/ wholesale as zig-out/web/songs/ plus
// songs.json at the top, so the page fetches `songs.json` and then
// `songs/<main>`; a project's song files are fetched beside it by its own
// spelling, which is why gallery/duet/co-demo.zon's "../swm/congabeat.swm"
// lands in gallery/swm/ — the same folder Hermit's examples went into.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const GALLERY = path.join(ROOT, 'gallery');
const OUT = path.join(GALLERY, 'songs.json');

// ---------------------------------------------------------------- the folders
const FOLDERS = {
  duet: { group: 'DUET DEMOS', license: 'GPL-2.0-or-later', source: 'tests/corpus/ in this repository' },
  swm: { group: 'SID-WIZARD EXAMPLES', license: 'WTFPL', source: 'SID-Wizard 1.97, resources/examples/ (Hermit)' },
  it: { group: 'IT MODULES', license: '', source: '' }, // per file, below
};
const ORDER = ['duet', 'swm', 'it'];

// DUET's own demos: the title is ours to write, and a project's song files are
// not entries of their own (co-demo.it is half of co-demo.zon, not a song to pick)
const DUET = {
  'co-demo.zon': ['M8 Co-Play Demo (an .it and an .swm on one clock)', 'm64 + Claude (the SID half: Hermit)'],
  'co3-demo.zon': ['CO3 SD FX Duet (3 chips)', 'm64 + Claude'],
  'hybrid-demo.it': ['hybrid demo (SID columns inside an .it)', 'm64 + Claude'],
  'bam1.zon': ['bam1 (hybrid: 4 IT channels and an 8580)', 'm64'],
  'test1.zon': ['duet-test (58 channels, 2 chips)', 'm64'],
  'dust-demo.zon': ['dust-demo (DUST, the default patch)', 'm64 + Claude'],
  'dust-topos.zon': ['dust-topos (DUST)', 'm64 + Claude'],
  'dust-cloud.zon': ['dust-cloud (DUST, the grain engine)', 'm64 + Claude'],
  'dust-wobble.zon': ['dust-wobble (DUST)', 'm64 + Claude'],
  'dusk-first.zon': ['dusk first (DUSK)', 'm64 + Claude'],
  'acid-demo.zon': ['acid demo (DUSK, the 303 filter)', 'm64 + Claude'],
  'acid-demo2.zon': ['acid demo II (DUSK)', 'm64 + Claude'],
  'sends.zon': ['send automation (the mixer\'s sends)', 'm64 + Claude'],
};
// The IT modules: found on The Mod Archive with a licence deed that allows
// redistribution, downloaded in s137. Each row is its artist, its licence and
// the page it came from — CC BY asks for exactly that, and the rest deserve it.
const IT = {
  'tix0.it': ['NEPTUNIUM237', 'Public Domain', 'https://modarchive.org/index.php?request=view_by_moduleid&query=208927'],
  'neptunium237_-_stars.it': ['NEPTUNIUM237', 'Public Domain', 'https://modarchive.org/index.php?request=view_by_moduleid&query=213283'],
  'breakingthrough.it': ['Beyond', 'Public Domain', 'https://modarchive.org/index.php?request=view_by_moduleid&query=172073'],
  'ekorren_-_littledanyjel.it': ['Beyond', 'Public Domain', 'https://modarchive.org/index.php?request=view_by_moduleid&query=176209'],
  'pxf_squarevox.it': ['elPatrixF', 'CC BY 4.0', 'https://modarchive.org/index.php?request=view_by_moduleid&query=175472'],
  'djfl_-_unafraid.it': ['Djego Flochs (djfl)', 'CC BY 4.0', 'https://modarchive.org/index.php?request=view_by_moduleid&query=210671'],
  'k_jose_-_a_light_waltz.it': ['K. Jose', 'CC0 1.0', 'https://modarchive.org/index.php?request=view_by_moduleid&query=209322'],
};

// ------------------------------------------------------------- the headers
// The same bytes the page's files panel reads: an .it spells IMPM at 0 and its
// title at 4; a SID-Wizard module opens with its C64 load address, so its magic
// sits at 2 and its 40-char AUTHOR:TITLE at 2 + the offset the magic picks
// (src/sid/swmod.zig's layout table).
const SW_LOAD = 2, SW_AUTHOR = { SWM1: 24, SWMS: 24, SWMT: 25, SWMQ: 29 };
const SW_CHIPS = { SWM1: 1, SWMS: 2, SWMT: 3, SWMQ: 4 };
const text = (buf) => buf.toString('latin1').replace(/[\0-\x1f]/g, ' ').trim();

function readHeader(file) {
  const b = fs.readFileSync(file), ext = path.extname(file).toLowerCase();
  if (ext === '.zon') {
    const s = b.toString('utf8');
    return { title: (/\.name\s*=\s*"([^"]*)"/.exec(s) || [, ''])[1], by: (/\.author\s*=\s*"([^"]*)"/.exec(s) || [, ''])[1] };
  }
  if (ext === '.it') {
    if (text(b.subarray(0, 4)) !== 'IMPM') throw new Error(file + ': not an .it');
    return { title: text(b.subarray(4, 30)), by: '' };
  }
  const magic = text(b.subarray(SW_LOAD, SW_LOAD + 4)), off = SW_AUTHOR[magic];
  if (!off) throw new Error(file + ': not a SID-Wizard module (magic "' + magic + '")');
  const field = text(b.subarray(SW_LOAD + off, SW_LOAD + off + 40)), i = field.indexOf(':');
  return { title: (i < 0 ? field : field.slice(i + 1)).trim(), by: i < 0 ? '' : field.slice(0, i).trim(), chips: SW_CHIPS[magic] };
}

// a project's song files are named INSIDE it, and are never entries of their own
function songFilesOf(file) {
  if (path.extname(file).toLowerCase() !== '.zon') return [];
  const s = fs.readFileSync(file, 'utf8');
  return [...s.matchAll(/\.(it|swm)\s*=\s*"([^"]+)"/g)].map((m) => m[2]);
}

// --------------------------------------------------------------- the manifest
function build() {
  const rows = [], notEntries = new Set();
  for (const folder of ORDER) {
    const dir = path.join(GALLERY, folder);
    for (const name of fs.readdirSync(dir).sort()) {
      const rel = folder + '/' + name;
      if (!/\.(it|swm|sws|swt|swq|zon)$/i.test(name)) continue;
      // A project's song files, kept BESIDE it, are halves of it, not songs to
      // pick; one it borrows from another folder is still a song of its own —
      // co-demo.zon plays Hermit's congabeat.swm, which stands in the gallery too.
      for (const s of songFilesOf(path.join(dir, name))) {
        const p = path.posix.normalize(folder + '/' + s);
        if (path.posix.dirname(p) === folder) notEntries.add(p);
      }
      rows.push({ folder, name, rel, file: path.join(dir, name) });
    }
  }
  const out = [];
  for (const r of rows) {
    if (notEntries.has(r.rel)) continue; // a project's own song file
    const h = readHeader(r.file);
    let title = h.title, by = h.by, license = FOLDERS[r.folder].license, source = FOLDERS[r.folder].source;
    if (r.folder === 'duet') {
      const hand = DUET[r.name];
      if (!hand) throw new Error('gallery/duet/' + r.name + ' has no row in this tool\'s DUET table');
      [title, by] = hand;
    } else if (r.folder === 'it') {
      const hand = IT[r.name];
      if (!hand) throw new Error('gallery/it/' + r.name + ' has no row in this tool\'s IT table');
      [by, license, source] = hand;
      if (!title) title = r.name;
    } else if (!title) title = r.name;
    out.push({ main: r.rel, title, by, group: FOLDERS[r.folder].group, license, source });
  }
  return out;
}

// ------------------------------------------------------- the local gallery
// local/ is m64's own: songs that play here and never ship (no licence deed,
// talk material, work in progress). Every subfolder is one group; a file's
// credit comes from local/credits.json when there is one, the header's
// AUTHOR:TITLE otherwise. No hand table here — nothing in local/ is ours to
// list in a tracked file. A subfolder whose name starts with `_` is skipped
// (local/_leads/: the files that play WRONG, kept for the engine, not for the
// ear).
const LOCAL = path.join(ROOT, 'local');
function buildLocal() {
  const credits = fs.existsSync(path.join(LOCAL, 'credits.json')) ? JSON.parse(fs.readFileSync(path.join(LOCAL, 'credits.json'), 'utf8')) : {};
  const rows = [], notEntries = new Set();
  const walk = (dir, rel) => {
    for (const name of fs.readdirSync(dir).sort()) {
      const full = path.join(dir, name), r = rel ? rel + '/' + name : name;
      if (fs.statSync(full).isDirectory()) { if (!name.startsWith('_')) walk(full, r); continue; } // _leads/ and the like: kept, not listed
      if (!rel || !/\.(it|swm|sws|swt|swq|zon)$/i.test(name)) continue; // the top level holds no songs
      for (const sf of songFilesOf(full)) notEntries.add(path.posix.normalize(path.posix.dirname(r) + '/' + sf));
      rows.push({ rel: r, file: full });
    }
  };
  walk(LOCAL, '');
  const out = [];
  for (const r of rows) {
    if (notEntries.has(r.rel)) continue;
    const h = readHeader(r.file), c = credits[r.rel] || {};
    const group = 'LOCAL · ' + r.rel.split('/')[0].toUpperCase();
    out.push({ main: 'local/' + r.rel, title: c.title || h.title || path.basename(r.rel), by: c.by || h.by || '', group,
      license: c.license || '© the author — a local copy, not redistributed', source: c.source || '', note: c.note || '' });
  }
  return out;
}

// ------------------------------------------------------------------ the modes
const args = process.argv.slice(2);
if (args.includes('--local')) {
  const local = buildLocal(), outLocal = path.join(LOCAL, 'songs.json');
  fs.writeFileSync(outLocal, JSON.stringify(local, null, 1) + '\n');
  const byGroup = {};
  for (const s of local) byGroup[s.group] = (byGroup[s.group] || 0) + 1;
  console.log(`local/songs.json: ${local.length} songs  ` + (Object.entries(byGroup).map(([g, n]) => `${g} ${n}`).join('  ·  ') || '(local/ holds no songs)'));
  process.exit(0);
}
const songs = build();
const json = JSON.stringify(songs, null, 1) + '\n';

if (args.includes('--verify')) {
  const wasm = path.join(ROOT, 'zig-out', 'web', 'duet.wasm');
  if (!fs.existsSync(wasm)) { console.error('gallery-manifest: ' + wasm + ' missing - run zig build wasm'); process.exit(2); }
  const tmp = path.join(ROOT, '.zig-cache', 'gallery-verify.wav');
  let ok = 0, bad = 0;
  for (const s of songs) {
    const file = path.join(GALLERY, s.main);
    try {
      const out = execFileSync('node', ['--no-warnings', path.join(ROOT, 'tools', 'wasmplay.mjs'), '-s', '5', wasm, file, tmp], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
      const rate = /= ([0-9.]+)x real time/.exec(out), frames = /(\d+) frames/.exec(out);
      if (!frames || Number(frames[1]) < 48000) throw new Error('played ' + (frames ? frames[1] : '0') + ' frames');
      ok++;
      console.log(`ok    ${s.main.padEnd(38)} ${String(frames[1]).padStart(7)} frames  ${rate ? rate[1] + 'x' : ''}`);
    } catch (e) {
      bad++;
      const why = (e.stderr || '').trim().split('\n').pop() || String(e.message).split('\n')[0];
      console.log(`FAIL  ${s.main.padEnd(38)} ${why.slice(0, 100)}`);
    }
  }
  console.log(`\ngallery: ${songs.length} songs  ok ${ok}  FAILURES ${bad}`);
  process.exit(bad ? 1 : 0);
}

if (args.includes('--check')) {
  const have = fs.existsSync(OUT) ? fs.readFileSync(OUT, 'utf8') : '';
  if (have !== json) { console.error('gallery-manifest: gallery/songs.json is out of date - run `node tools/gallery-manifest.mjs`'); process.exit(1); }
  console.log(`gallery-manifest: gallery/songs.json is current (${songs.length} songs)`);
  process.exit(0);
}

fs.writeFileSync(OUT, json);
const byGroup = {};
for (const s of songs) byGroup[s.group] = (byGroup[s.group] || 0) + 1;
console.log(`gallery/songs.json: ${songs.length} songs  ` + Object.entries(byGroup).map(([g, n]) => `${g} ${n}`).join('  ·  '));
