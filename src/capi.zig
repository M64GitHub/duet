//! THE C ABI (XXI.e) — a STUB in XXI.c: `zig build lib` builds
//! libduet.a and libduet.dylib/.so over this file, so the artifact, its
//! link line (reSID + libc++, NO miniaudio) and the module boundary are
//! proven before the surface exists. XXI.e fills it — DESIGN-LIBDUET
//! § 5.2: opaque handles, the `duet_` prefix, libopenmpt's verbs where
//! they exist — and adds include/duet.h + examples/.

const duet = @import("duet");

/// The library's version string — the C ABI's first export.
export fn duet_version() [*:0]const u8 {
    return duet.version.STRING;
}
