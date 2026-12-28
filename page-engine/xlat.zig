//! DUET's translating paste (src/app/ui/fxacross.zig: effects from one kind of column to another) as a small
//! WebAssembly file for the product page. `column` does what `translateCell` in src/app/main.zig does, for a column of
//! whole cells, with a chord table of its own. Built by build.sh. GPL-2.0-or-later.
const std = @import("std");
const fxa = @import("fxacross");
const duet = @import("duet");
const itf = duet.it.format;
const chordedit = fxa.page_chordedit;

const MAX = 64;
/// In and out: 6 bytes a cell, as in DUET's Cell: note ins volcmd volparam fx fxparam.
export var cells: [MAX * 6]u8 = @splat(0);
export var text: [4096]u8 = @splat(0);
export var chords: [255]u8 = @splat(0);
var chords_len: usize = 0;

fn chordFor(x: u8, y: u8) ?u8 {
    const want = [3]u8{ 0, x, y };
    var free: u8 = 0;
    var n: u8 = 1;
    while (n <= chordedit.MAX_CHORD) : (n += 1) {
        const v = chordedit.view(chords[0..chords_len], n);
        if (v.exists and v.term == chordedit.LOOP and std.mem.eql(u8, v.entries, &want)) {
            rep.noteChord(n, false);
            return n;
        }
        if (free == 0 and (!v.exists or v.entries.len == 0)) free = n;
    }
    if (free == 0) return null;
    var out: [255]u8 = undefined;
    const b = chordedit.rebuild(chords[0..chords_len], free, &want, chordedit.LOOP, &out) orelse return null;
    @memcpy(chords[0..b.len], b);
    chords_len = b.len;
    rep.noteChord(free, true);
    return free;
}

export fn chordsLen() usize {
    return chords_len;
}
export fn setChordsLen(n: usize) void {
    chords_len = @min(n, chords.len);
}

/// `begin` starts a report, `column` translates `n` cells of one column in place, `end` writes the report to
/// `text` and answers its length. Dialects: it sd swm dust dusk = 0..4.
var rep: fxa.Report = .{};
export fn begin(from: u8, to: u8) void {
    rep = .{ .from = @enumFromInt(from), .to = @enumFromInt(to) };
}
export fn column(n: usize, dialect: u8) void {
    const from = rep.from;
    const to: fxa.Dialect = @enumFromInt(dialect); // a wide block meets a new dialect at every column
    var mem = fxa.Mem{};
    for (0..@min(n, MAX)) |i| {
        const b = cells[i * 6 ..][0..6];
        const src = itf.Cell{ .note = b[0], .ins = b[1], .volcmd = @enumFromInt(b[2]), .volparam = b[3], .fx = b[4], .fxparam = b[5] };
        var dst = itf.Cell{ .note = b[0] };
        const reading = fxa.decode(from, src, &mem, chords[0..chords_len]);
        var taken = false;
        for ([_]fxa.Field{ .fx, .note, .ins, .vol }) |want| for (reading.r[0..reading.n]) |rd| {
            if (rd.field != want) continue;
            const g = switch (rd.out) {
                .drop => |why| {
                    rep.add(rd.label, .{ .drop = why }, rd.partial, .{});
                    continue;
                },
                .g => |g| g,
            };
            var land = switch (fxa.encode(to, g)) {
                .drop => |why| {
                    rep.add(rd.label, .{ .drop = why }, rd.partial, .{});
                    continue;
                },
                .land => |l| l,
            };
            if (land.chord) |sem| {
                const c = chordFor(sem[0], sem[1]) orelse {
                    rep.add(rd.label, .{ .drop = .chords_full }, null, .{});
                    continue;
                };
                land.fx = .{ .fx = 0x07, .param = c };
                land.chord = null;
            }
            if (land.fx) |p| {
                if (taken) {
                    rep.add(rd.label, .{ .drop = .one_fx_column }, rd.partial, .{});
                    continue;
                }
                dst.fx = p.fx;
                dst.fxparam = p.param;
                taken = true;
            }
            if (land.vol) |v| {
                dst.volcmd = v.cmd;
                dst.volparam = v.param;
            }
            if (land.note_if_free) |nn| {
                if (dst.note != 0) {
                    rep.add(rd.label, .{ .drop = .instrument_owns }, rd.partial, .{});
                    continue;
                }
                dst.note = nn;
            }
            rep.add(rd.label, .{ .g = g }, rd.partial orelse land.partial, fxa.dstLabel(to, land));
        };
        b.* = .{ dst.note, 0, @intFromEnum(dst.volcmd), dst.volparam, dst.fx, dst.fxparam };
    }
}
export fn translated() u32 {
    return rep.translated;
}
export fn dropped() u32 {
    return rep.dropped;
}
/// The report as DUET's popup prints it: the headline, a line per command, the chord line.
export fn end() usize {
    var w = std.Io.Writer.fixed(&text);
    var buf: [160]u8 = undefined;
    w.print("{s}\n", .{fxa.headline(&rep, &buf)}) catch {};
    for (0..rep.n) |i| w.print("{s}\n", .{fxa.rowText(&rep, i, &buf)}) catch {};
    if (fxa.chordLine(&rep, &buf)) |c| w.print("{s}\n", .{c}) catch {};
    return w.buffered().len;
}
