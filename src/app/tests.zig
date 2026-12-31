//! THE APP'S TEST ROOT (XXI.c) — the movy-free reducers and the app's
//! own pieces: the undo store, the CPU meter's ballistics, the keymap,
//! THE SCOPE's engine, every editor. The library tests itself from
//! src/duet.zig; a file belongs to ONE module, so nothing here reaches
//! an engine file except through `@import("duet")` — which is how the
//! reducers reach it too.

test {
    _ = @import("undo.zig"); // THE UNDO STORE — scopes, gestures, no branches
    _ = @import("stepland.zig"); // XXXIV.2d3 WHAT A STEP WRITES — one line per thing, a gesture over several is linked
    _ = @import("swland.zig"); // XXXIV.2 A SID INSTRUMENT LANDS — import, IMPORT ALL, ^D, LOAD: one group, one ^Z
    _ = @import("seqland.zig"); // XXXIV.2b AN ORDERLIST EDIT LANDS — one track's or a whole row, and which history ^Z takes
    _ = @import("seqdup.zig"); // XXXV.6 DUPLICATE AS NEW ON SWM SONG — a row or one voice as new, one step for the lists and the phrases
    _ = @import("wavsheet.zig"); // XXXI THE WAV SHEET — addresses, names
    _ = @import("ui/keymap.zig");
    _ = @import("ui/vizmath.zig"); // visualizer FFT/ballistics/geometry
    _ = @import("ui/scope.zig"); // XVIII THE SCOPE — trigger, timebase, volts
    _ = @import("ui/oscview.zig"); // XVIII.j THE HELD SCALE — the reader's gain law (s142)
    _ = @import("gate.zig"); // XXXV.4 THE GATE — an edit under a playing song, a thread that plays the callback
    _ = @import("flow_tests.zig"); // ... and what an edit does to an Engine that plays
    _ = @import("load.zig"); // THE CPU METER (s64) — the callback's own load
    _ = @import("wavfile.zig"); // XXI.e THE I/O PURGE — the wav writer, uniquePath, the sinks, the file writers
    _ = @import("savefile.zig"); // XXXIV.2d1 A SAVE DESTROYS NOTHING — written beside, swapped at the end; links, permissions, pipes
    _ = @import("sidexport.zig"); // EXPORT .SID — its words: what is in the file, what is not, why there is none
    _ = @import("chipfile.zig"); // XXXIV.2e A MODULE'S CHIP — the line beside it, read, written, left alone
    _ = @import("seen.zig"); // XXXIV.2f WHAT DUET LAST SAW OF A FILE — other bytes are a change, a new date is none
    _ = @import("ui/screens.zig"); // THE SCREEN LIST — rungs + the pair
    _ = @import("ui/widgets.zig"); // the form kit reducer
    _ = @import("ui/theme.zig"); // THE COLOUR SCHEMES (s166) — apply, names, contrast
    _ = @import("ui/whereami.zig"); // the label in the top line, the big name
    _ = @import("ui/recentpick.zig"); // CTRL+P on PROJECT
    _ = @import("ui/motion.zig"); // THE FRAME CLOCK (XXVIII D) — settled in every dump
    _ = @import("ui/patedit.zig"); // the pattern editor reducer
    _ = @import("ui/patchpick.zig"); // XXXV.3 THE PICKED PATCH — a step in the list, a landing, MOVE TO, CLEAR
    _ = @import("ui/patsel.zig"); // THE MARK (XII) — the grid's selection
    _ = @import("ui/fxacross.zig"); // THE FX TRANSLATE (XII.7) — the five dialects' gestures
    _ = @import("ui/opspick.zig"); // ... and the ops picker, ^P on the grid and on an instrument (XII.3, XXXIV.2)
    _ = @import("ui/pageops.zig"); // ... and what it offers on SONG, SWM SONG and the mixers (XXXIV.2b)
    _ = @import("ui/fxpick.zig"); // ... and THE FX PICKER's lists + rules
    _ = @import("ui/ordedit.zig"); // the song screen: orders + channels
    _ = @import("ui/seqedit.zig"); // ... and the SWM face: the sequence keys
    _ = @import("ui/seqpick.zig"); // ... and its kind picker (s72)
    _ = @import("ui/helpview.zig"); // the help popup: the clipped, scrolling pane
    _ = @import("ui/songview.zig"); // the song clock + the density strip
    _ = @import("ui/swiedit.zig"); // the SWI instrument editor reducer
    _ = @import("ui/smpedit.zig"); // ... and the IT sample editor reducer
    _ = @import("ui/insedit.zig"); // ... and the IT instrument editor (I.2b)
    _ = @import("ui/envedit.zig"); // ... and its envelope graph editor (I.2c)
    _ = @import("ui/mixedit.zig"); // ... and THE MIXER's strips (M17, I.3b)
    _ = @import("ui/fxedit.zig"); // ... and the SEND FX page (M32)
    _ = @import("ui/exportedit.zig"); // ... and THE BOUNCE's popup (M18, I.4b)
    _ = @import("ui/bounceedit.zig"); // ... and THE BLOCK BOUNCE's (M39)
    _ = @import("ui/sheetedit.zig"); // ... and THE WAV SHEET's (XXXI)
    _ = @import("ui/slotmove.zig"); // XXXIV.4 MOVE TO ... — its number, a paste, what it says of the notes
    _ = @import("ui/welcome.zig");
    _ = @import("ui/uskeys.zig"); // a key's character and its place, six keyboards
    _ = @import("place.zig"); // where a song may be kept: never in an app
    _ = @import("ui/question.zig"); // XXXIV.2d2 THE QUESTION BEFORE A SONG GOES AWAY — its answers, a paste, 80x24
    _ = @import("rescue.zig"); // XXXIV.2g THE RESCUE COPY — a folder per DUET, its lock, one whole copy always, the side thread
    _ = @import("ui/rescueask.zig"); // ... and THE OFFER at a start — its answers, a paste, the list, 80x24
    _ = @import("ui/savednote.zig"); // XXXIV.2h THE NOTE AFTER A SAVE — its two faces, its keys, 80x24
    _ = @import("ui/pcmedit.zig"); // ... and THE SAMPLE SURGERY's op engine (M40)
    _ = @import("ui/chordedit.zig"); // ... and the SWM chord table (IV.4)
    _ = @import("ui/tempoedit.zig"); // ... and the SWM tempo programs (s80)
    _ = @import("ui/signed.zig"); // XXXV.3 `-12`, the minus first — the synth faces and the I## editor
    _ = @import("ui/dustedit.zig"); // ... and DUST's patch faces (XIII.b)
    _ = @import("ui/insimport.zig"); // ... and THE IMPORT's picker + chord plan
    _ = @import("ui/insclip.zig"); // XXXII AN INSTRUMENT, COPIED — the copy it owns, where its samples and its chord land
    _ = @import("ui/tabclip.zig"); // XXXIV.3c ONE TABLE OF IT, COPIED — or one chord, by where the cursor is
    _ = @import("clipfile.zig"); // XXXIV.3 ONE CLIPBOARD — the shared folder: names, rings, two writers at once
    _ = @import("clipitem.zig"); // ... and what an item holds, as bytes that stay readable
    _ = @import("config.zig"); // XXXIII THE RECENT LIST — newest first, twelve, the prune, the fixture
    _ = @import("ui/filedialog.zig"); // ... and the file dialog: fuzzy + the mode's ext narrowing (s46)
    _ = @import("ui/savereport.zig"); // ... and THE SAVE REPORT's derivation (VIII.5)
    _ = @import("ui/projview.zig"); // ... and THE COCKPIT's height-driven rhythm (s60)
    _ = @import("ui/insview.zig"); // ... and THE DETAIL PANE's title row (s108)
    _ = @import("ui/hud.zig"); // THE RACK'S ADDRESS SPACES — insSlotOf (VII.3)
    _ = @import("ui/jump.zig"); // XXXV.8 ALT AND AN ARROW JUMPS — every list, table and popup, against plain steps
    _ = @import("ui/vizview.zig"); // THE VU PAGE's column map (s119c)
}

test "no sentence on the screen spells an F-key by hand: another layout has other keys" {
    const std = @import("std");
    const t = std.testing;
    var dir = try std.fs.cwd().openDir("src/app/ui", .{ .iterate = true });
    defer dir.close();
    var it = dir.iterate();
    var files: std.ArrayList([]u8) = .{};
    defer {
        for (files.items) |f| t.allocator.free(f);
        files.deinit(t.allocator);
    }
    try files.append(t.allocator, try t.allocator.dupe(u8, "src/app/main.zig"));
    while (try it.next()) |e| {
        // the layouts themselves, and the help, which has a test of its own for this
        if (!std.mem.endsWith(u8, e.name, ".zig") or std.mem.eql(u8, e.name, "keymap.zig") or std.mem.eql(u8, e.name, "helpview.zig")) continue;
        try files.append(t.allocator, try std.fmt.allocPrint(t.allocator, "src/app/ui/{s}", .{e.name}));
    }
    var found: usize = 0;
    for (files.items) |path| {
        const src = try std.fs.cwd().readFileAlloc(t.allocator, path, 4 << 20);
        defer t.allocator.free(src);
        var lines = std.mem.splitScalar(u8, src, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            n += 1;
            if (std.mem.startsWith(u8, line, "test \"")) break; // tests say what they expect
            const text = std.mem.trimLeft(u8, line, " ");
            if (std.mem.startsWith(u8, text, "//") or std.mem.startsWith(u8, text, "\\\\")) continue;
            // the two sentences that ARE about a layout, and the line of a State without one
            if (std.mem.indexOf(u8, line, "\"KEYS: ") != null or std.mem.indexOf(u8, line, "\"F5 play  F7 cont") != null) continue;
            var in_text = false;
            for (line, 0..) |ch, i| {
                if (ch == '"') in_text = !in_text;
                if (!in_text or ch != 'F' or i + 1 == line.len or !std.ascii.isDigit(line[i + 1]) or line[i + 1] == '0') continue;
                const before = line[i - 1];
                // `1-F8`, `$F8`, `0F1` are numbers
                if (std.ascii.isAlphanumeric(before) or before == '-' or before == '$' or before == '#') continue;
                std.debug.print("{s}:{d}: {s}\n", .{ path, n, text });
                found += 1;
                break;
            }
        }
    }
    try t.expectEqual(0, found);
}
