#!/usr/bin/env node
// gallery-manifest — THE GALLERY's manifest, written from the files
// themselves (XXIII.b, s137). `gallery/` is a product, not a fixture: the
// songs the web player ships, each with who made it, under what licence, and
// where it came from. A project says its `.name` and `.author`, a SID-Wizard
// module its own AUTHOR:TITLE in its header, an .it its title at offset 4.
// What a file cannot say (the licence, the source, who made an .it) lives in
// the tables below and is edited HERE, not in the .json.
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
// spelling, so they stand in its folder.
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '..');
const GALLERY = path.join(ROOT, 'gallery');
const OUT = path.join(GALLERY, 'songs.json');

// ---------------------------------------------------------------- the groups
// In the order the page lists them: m64's songs first, a folder of
// gallery/songs/ is a group; then the modules by others.
const PACK = { by: 'm64', license: 'WTFPL', source: "DUET's demo pack" }; // gallery/songs/LICENSE.txt
const GROUPS = [
  { dir: 'songs/acid', group: 'ACID', ...PACK },
  { dir: 'songs/chiptune', group: 'CHIPTUNE', ...PACK },
  { dir: 'songs/trance', group: 'TRANCE', ...PACK },
  { dir: 'songs/one-sid', group: 'ONE SID', ...PACK },
  { dir: 'it', group: 'IT MODULES' }, // who, which licence, from where: per file, below
];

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
const SONG = /\.(it|swm|sws|swt|swq|zon)$/i;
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
  // a folder with songs that is no group would be shipped and never listed
  for (const e of fs.readdirSync(GALLERY, { recursive: true, withFileTypes: true })) {
    const dir = path.relative(GALLERY, e.parentPath || e.path).split(path.sep).join('/');
    if (e.isFile() && SONG.test(e.name) && !GROUPS.some((g) => g.dir === dir)) throw new Error('gallery/' + dir + '/' + e.name + ' is in no group of this tool\'s GROUPS table');
  }
  const out = [];
  for (const g of GROUPS) {
    const dir = path.join(GALLERY, g.dir), names = fs.readdirSync(dir).filter((n) => SONG.test(n)).sort();
    // a project's song files are halves of it, not songs to pick
    const halves = new Set(names.flatMap((n) => songFilesOf(path.join(dir, n))));
    for (const half of halves) if (!names.includes(half)) throw new Error('gallery/' + g.dir + ': a project names ' + half + ', which is not there');
    for (const name of names) {
      if (halves.has(name)) continue;
      const h = readHeader(path.join(dir, name)), rel = g.dir + '/' + name;
      let { by, license, source } = g;
      if (g.dir === 'it') {
        if (!IT[name]) throw new Error('gallery/' + rel + ' has no row in this tool\'s IT table');
        [by, license, source] = IT[name];
      } else if (h.by.toLowerCase() !== by) throw new Error('gallery/' + rel + ' says it is by "' + h.by + '", not by ' + by);
      out.push({ main: rel, title: h.title || name, by, group: g.group, license, source });
    }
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
      if (!rel || !SONG.test(name)) continue; // the top level holds no songs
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
