//! WASM boundary blobs — the packed little-endian formats that cross the
//! `tempura.wasm` linear-memory boundary, kept out of `wasm_entry.zig` so
//! both directions are natively testable (pacer's `src/Abi.zig`
//! discipline, which is SJON's `wasm_common` one). The JS glue in
//! `npm/tempura/src/blobs.js` mirrors each with one `DataView` pass.
//!
//! Four blobs, all outbound: tempura's inbound zones carry TEXT and
//! BYTES, never a packed structure, so there is no `'PACT'` twin here.
//!
//! ## `'TPDG'` — diagnostics out
//!
//! pacer's `'PACD'` layout, byte for byte, with tempura's `Diag.Code`
//! ordinals and tempura's THREE severities:
//!
//!     [magic u32]['TPDG'][version u32][count u32]
//!     count × { stage u8, severity u8, code u16, start u32, end u32,
//!               msg_len u32, msg bytes }
//!
//!     stage:    which producer's list the record came from —
//!               0 = the document load, 1 = the derivation, 2 = the
//!               verb that was called (a plan, an apply, a transaction,
//!               an undo, an export, a build, or a zone that could not
//!               hold an answer). A transaction's blob says which step
//!               stopped it, then that step's own records; a refused
//!               undo's is one `plan_stale`.
//!               pacer's `source` byte in the same slot; there it names
//!               the layer, here the stage, because tempura folds SJON's
//!               own diagnostics into `sjon_diagnostic` and one enum
//!               crosses the boundary.
//!     severity: `Diag.Severity`'s ordinal — 0 = error, 1 = warning,
//!               2 = info.
//!     code:     `Diag.Code`'s ordinal, APPEND-ONLY from E3.
//!
//! Spans are byte offsets into whatever the producer read — a document's
//! text for a load, a file's bytes for a dump — and the producer's
//! message says which (`Diag.Span`'s own header).
//!
//! ## `'TPTL'` — the timeline out
//!
//! `Derived` as a packed blob: the fixed header carries the facts that
//! are scalars, and everything that is a LIST rides the TLV section
//! stream after it (pacer's `'PACM'` shape):
//!
//!     [magic u32]['TPTL'][version u32]
//!     [length i64][loop_secs f64][end u8][integral u8][rsv u16][rsv u32]
//!         end: 0 = loop, 1 = hold (`TimeMap.End`'s ordinal).
//!         integral: whether the map took the exact integer path.
//!
//! then zero or more length-prefixed sections, walked to end-of-buffer:
//!
//!     [section_id u32][payload_len u32][payload : payload_len bytes]
//!
//! `section_id` is a 4-CC read LE (house magic style) and `payload_len`
//! counts the payload alone, so a decoder loops to the buffer's end,
//! dispatches the ids it knows and skips the rest by length (`off += 8 +
//! payload_len`). A decoder predating a section ignores it, and adding
//! one never bumps `TIMELINE_VERSION`. Each id appears at most once, in
//! the fixed order below, and a section whose count is 0 is OMITTED — an
//! empty and an absent section are the same thing to a decoder, which
//! keeps a bare blob byte-stable. Defined, in emission order:
//!
//!     'TSEG' tempo segments — [count u32] then count × 32
//!         { tick i64, us f64, tps f64, start_sec f64 }
//!
//!     'TMET' meter segments — [count u32] then count × 32
//!         { tick i64, first_bar i64, beats_before i64, n u8, d u8, rsv u8×6 }
//!
//!     'TBAR' the bar table's SHAPE — [count u32][rsv u32][last_start i64].
//!       A summary, deliberately: the table is one `i64` per bar up to
//!       `:length` and `TimeMap.MAX_BARS` is 2^20 of them, so copying it
//!       would cost eight megabytes of a zone for something 'TMET' already
//!       determines (each meter segment names its first bar and its bar
//!       length). What a host cannot recompute — how many bars there are
//!       and where the last one starts — is what rides.
//!
//!     'TSEC' sections — [count u32] then count × (20 + name_len)
//!         { at i64, dur i64, name_len u16, rsv u16, name bytes }
//!
//!     'TCUE' cues — [count u32] then count × (12 + name_len)
//!         { at i64, name_len u16, rsv u16, name bytes }
//!
//!     'TLAN' the lane index — [count u32] then count × (32 + name_len)
//!         { kind u8 (`Doc.LaneKind`'s ordinal), bound u8, name_len u16,
//!           onsets u32, steps u32, first_tick i64, last_tick i64,
//!           rsv u32, name bytes }
//!       `first_tick` / `last_tick` are the lane's first and last onset,
//!       both 0 when it has none — the two facts `Derived.echo` prints,
//!       computed here so a host never walks an onset list to draw a
//!       lane's extent.
//!
//!     'TCID' cue ids — [count u32] then count × { id_len u16, rsv u16,
//!       id bytes }, index-parallel to 'TCUE'. `id_len 0` is a cue with
//!       no `:id`. Present iff at least one cue carries one, and then
//!       its count IS the cue count, so a decoder attaches an id by
//!       index. An id is a name and rides through `wireName` like one.
//!
//!     'TEND' how each section closes — [count u32] then count ×
//!       { kind u8, rsv u8×3, rsv u32 } (8 bytes), index-parallel to
//!       'TSEC'. kind: 0 = by `:dur` (or the `:length` default), 1 = by a
//!       literal `:until`, 2 = by a relational `:until` (whose record
//!       also rides 'TREL'). Present iff at least one section is not 0.
//!
//!     'TREL' the relations that resolved — [count u32][rsv u32] then
//!       count × 64 bytes:
//!
//!         tick            i64   where the relation landed
//!         owner           u8    0 section start, 1 section end,
//!                               2 cue position, 3 note, 4 keyframe,
//!                               5 clip, 6 placement, 7 origin from,
//!                               8 origin until
//!         edge            u8    `Relations.Edge`'s ordinal: 0 start,
//!                               1 end, 2 at-cue
//!         landmark        u8    what it names: 0 section, 1 cue
//!         scope           u8    0 timeline, 1 phrase
//!         unit            u8    `Pos.Unit`'s ordinal, 0xff when no
//!                               offset was written
//!         rsv             u8×3
//!         offset          f64   the offset's value; 0 when none
//!         owner_index     u32   landmarks: the section's / cue's index
//!                               in document order; content: the lane's
//!                               index in `Derived.lanes` (inside its
//!                               phrase when scope is 1); an origin: its
//!                               lane's index; a placement: its index in
//!                               `Doc.places`
//!         item_index      u32   content only: the item's index among its
//!                               own kind on that lane, the origin's index
//!                               in its lane's `origins`, or 0xffffffff
//!                               for a landmark or a placement
//!         phrase_index    u32   scope 1 only: the phrase's index in
//!                               `Doc.phrases`; 0xffffffff otherwise
//!         landmark_index  u32   the named section's / cue's index in
//!                               document order
//!         rel_start, rel_end            u32×2   the relation form
//!         target_start, target_end      u32×2   the landmark's token
//!         offset_start, offset_end      u32×2   the offset token; both 0
//!                                               when none was written
//!
//!       Records are in DOCUMENT order: every section (its start
//!       relation if any, then its end relation if any), every cue (its
//!       `:at` relation if any), then every `Derived.relations.content`
//!       slot — lane content, phrase content, then every placement's
//!       `:at`, then every formula lane origin's `from` and `until`.
//!       Only an edge WRITTEN as a relation has a record.
//!
//!     'TPLC' the placement lanes — [count u32][rsv u32] then, per
//!       placement lane in 'TLAN' order, a record:
//!
//!         place        u32   the `(place …)`'s index in `Doc.places`
//!         bind         u32   the `(bind …)`'s index in that placement
//!         output       u8    0 none, 1 packet, 2 age
//!         rsv          u8×3
//!         target_len   u16
//!         rsv          u16
//!         target       target_len bytes
//!
//!       `Derived.lanes` lists the placement lanes after the declared
//!       ones, so a decoder attaches the records to the last `count`
//!       'TLAN' entries. Present iff the derivation has one, so a
//!       document without a `(place …)` encodes to exactly the bytes it
//!       always did.
//!
//! A name's length is a `u16`, and nothing upstream bounds a name to it:
//! a `(cue :name "…")` is a string in a document the doc zone holds a
//! megabyte of, and a `.mid` marker is as long as its file says. So a
//! name past 65 535 bytes rides CUT, at the last UTF-8 boundary that fits
//! (`wireName`) — the one spelling of "too long" a fixed-width length
//! has, and never a wrapped length or a record that lies about its size.
//!
//! ## `'TPPH'` — one playhead out
//!
//! A single fixed record, 80 bytes plus its section-id tail:
//!
//!     [magic u32]['TPPH'][version u32]
//!     [tick i64][bar i64][beat i64][sub_ticks i64][seconds_into_bar f64]
//!     [flags u8][refused u8][section_count u16]
//!     [prev_cue u32][next_cue u32][order u32][row u32][rsv u32]
//!     [tick_in_row i64]
//!     section_count × { section_id u32 }
//!
//!     section_count: sections may overlap, so a tick can sit in any
//!              number of them; past 65 535 the record carries the FIRST
//!              65 535 in document order (`wireSections`), for the same
//!              reason a name is cut.
//!     flags:   bit0 = prev_cue present, bit1 = next_cue present,
//!              bit2 = the tracker position (order/row/tick_in_row) present.
//!     refused: 0 = a real position, 1 = tick-overflow, 2 = non-finite-time
//!              (`Refusal`'s ordinal). `Playhead.at` takes SECONDS from
//!              outside, so the two host guards ride out with it; on a
//!              refusal every other field is zero.
//!
//! ## `'TPMP'`, the position map out
//!
//! `Result.map`, one record per emitted position (plan 08's T1 ruling,
//! 2026-10-04). Layout:
//!
//!     [magic u32]['TPMP'][version u32][count u32]
//!     count × { text_start u32, text_end u32, doc_count u32,
//!               doc_count × { start u32, end u32 } }
//!
//!     text_*: byte offsets into the score text, in the count's emission
//!             order.
//!     doc_*:  byte offsets into the document text, one pair per
//!             document node the position came from; several when the
//!             exporter's arithmetic merged sources (aggregation onto
//!             one pacer tick, a coalesced tempo run). A bound curve
//!             lane's key names the lane, one pair however many steps
//!             the budget collapsed: no document node stands for those
//!             steps, while a native keyframe keeps its own span and
//!             bypasses the budget.
//!
//! A host turns a `doc` span into an address with SJON's
//! `sjon_address_of_span` over the document text it already holds; that
//! end is SJON's and is deliberately not spelled here. `tpr_exportScoreMap`
//! writes this blob; `tpr_exportScore` writes the text it maps, and the
//! same flags export both, so the spans index that exact text.
//!
//! ## `'TPOR'`, the origins companion out
//!
//! `Result.origins`: the versioned companion to `'TPMP'`, one write per
//! mapped position that has a labelled span, and every origin a formula
//! lane declared. Layout:
//!
//!     [magic u32]['TPOR'][version u32 = 1]
//!     [write_count u32][origin_count u32]
//!     write_count × { [entry u32][contrib_count u32],
//!                     contrib_count × {
//!         span_start u32, span_end u32,
//!         role u8, edge u8, rsv u16,
//!         place u32, bind u32, child u32, repeat u32 } }
//!     origin_count × {
//!         lane u32, kind u8, outside u8, has_until u8, rsv u8,
//!         from_tick i64, from_edge u8, rsv u8×7,
//!         from_form, from_target, from_offset, from_declaration
//!             (u32×2 each),
//!         until_tick i64, until_edge u8, rsv u8×7,
//!         until_form, until_target, until_offset, until_declaration
//!             (u32×2 each) }
//!
//!     entry:  indexes `'TPMP'`'s records, so a host that walks the map
//!             looks its write up by entry. A write is present exactly
//!             when some contribution is labelled; role `none` labels a
//!             span only beside one (an events idle key), so an entry
//!             with nothing to add — the transport's points, a
//!             pass-through root — has no companion record.
//!     role:   `export/score.zig`'s `Role` ordinal, APPEND-ONLY.
//!     edge:   `Relations.Edge`'s ordinal; 0xff when the contribution is
//!             not one of the four relation roles.
//!     place/bind/child/repeat: 0xffffffff is absent. `place` is the
//!             `(place …)`'s index for a placement and a legacy clip's
//!             index on its lane for a clip's content; `bind` is set only
//!             for a placement — but a placement's OWN form (role
//!             `placement`) carries `place` and no `bind`, exactly as a
//!             clip's content does. The two roles that name a placement
//!             are what tell them apart; an absent `bind` alone does not.
//!     kind/outside: `Doc.Origin.Kind` / `Doc.Origin.Outside` ordinals.
//!             `outside` is a `progress` origin's rule; a `since` has no
//!             window, and its byte is 0 and says nothing.
//!     has_until: 1 for a `progress` origin; the until_* fields are zero
//!             otherwise.
//!
//! Spans are document byte offsets, like `'TPMP'`'s doc spans.
//! `tpr_exportScoreOrigins` writes this blob into the map zone right
//! after the map it companions, with the same flags. `'TPMP'` never
//! reads it: the map's bytes are what they always were.
//!
//! ## Release policy
//!
//! Every surface here is append-only from E3, together with the `tpr_*`
//! export set and `Diag.Code`: append a TLV section, a trailing field or
//! an enum variant and the release is a MINOR; bump a blob `VERSION` or
//! reuse a section 4-CC and it is BREAKING (pacer's rule verbatim).

const std = @import("std");
const testing = std.testing;

const Diag = @import("Diag.zig");
const time = @import("time/time.zig");
const Doc = @import("doc/Value.zig");
const walk = @import("itf/walk.zig");
const exporter = @import("export/export.zig");
const time_test_support = @import("time/test_support.zig");

const Derived = time.derive.Derived;
const Playhead = time.Playhead;

/// The tracker position a document with no IT conductor reports: all
/// zeroes, which the record's `flags` bit 2 tells a host to ignore.
const no_tracker_position: walk.Position = .{ .order = 0, .row = 0, .tick_in_row = 0 };

/// This module's error set: a destination buffer too small for the blob.
/// Never a partial write — a caller that sees this has an untouched
/// buffer's worth of nothing, and `encodeDiags` (which truncates by
/// design, pacer's rule) does not return it.
pub const Error = error{BufferTooSmall};

// ---------------------------------------------------------------------------
// Magics, versions, widths
// ---------------------------------------------------------------------------

/// A four-character code read as a little-endian u32 — the house spelling
/// of a magic, so `"TPTL"` in a hex dump reads left to right.
fn fourcc(comptime tag: *const [4]u8) u32 {
    return std.mem.readInt(u32, tag, .little);
}

/// `"TPDG"` read LE.
pub const DIAGS_MAGIC: u32 = fourcc("TPDG");
pub const DIAGS_VERSION: u32 = 1;
/// `"TPTL"` read LE.
pub const TIMELINE_MAGIC: u32 = fourcc("TPTL");
pub const TIMELINE_VERSION: u32 = 1;
/// `"TPPH"` read LE.
pub const PLAYHEAD_MAGIC: u32 = fourcc("TPPH");
pub const PLAYHEAD_VERSION: u32 = 1;
/// `"TPMP"` read LE.
pub const MAP_MAGIC: u32 = fourcc("TPMP");
pub const MAP_VERSION: u32 = 1;
/// `"TPOR"` read LE.
pub const ORIGINS_MAGIC: u32 = fourcc("TPOR");
pub const ORIGINS_VERSION: u32 = 1;

pub const DIAGS_HEADER_LEN: usize = 12;
/// Fixed bytes per diagnostic record, before its message.
pub const DIAG_RECORD_LEN: usize = 16;

/// magic + version (8) + length/loop/end/integral/reserved (24).
pub const TIMELINE_HEADER_LEN: usize = 32;
/// A TLV frame's own header: `section_id` + `payload_len`.
pub const SECTION_HEADER_LEN: usize = 8;

pub const SEGMENTS_SECTION_ID: u32 = fourcc("TSEG");
pub const SEGMENT_REC_LEN: usize = 32;
pub const METERS_SECTION_ID: u32 = fourcc("TMET");
pub const METER_REC_LEN: usize = 32;
pub const BARS_SECTION_ID: u32 = fourcc("TBAR");
/// The whole `'TBAR'` payload: it is a summary, not a table.
pub const BARS_PAYLOAD_LEN: usize = 16;
pub const SECTIONS_SECTION_ID: u32 = fourcc("TSEC");
/// Fixed bytes per section record, before its name.
pub const SECTION_REC_LEN: usize = 20;
pub const CUES_SECTION_ID: u32 = fourcc("TCUE");
/// Fixed bytes per cue record, before its name.
pub const CUE_REC_LEN: usize = 12;
pub const LANES_SECTION_ID: u32 = fourcc("TLAN");
/// Fixed bytes per lane record, before its name.
pub const LANE_REC_LEN: usize = 32;
pub const CUE_IDS_SECTION_ID: u32 = fourcc("TCID");
/// The `'TCID'` record's fixed part, before the id: `id_len` + `rsv`.
pub const CUE_ID_REC_LEN: usize = 4;
pub const SECTION_ENDS_SECTION_ID: u32 = fourcc("TEND");
/// `{ kind u8, rsv u8×3, rsv u32 }`.
pub const SECTION_END_REC_LEN: usize = 8;
pub const RELATIONS_SECTION_ID: u32 = fourcc("TREL");
/// One relation record: every field the header lists.
pub const RELATION_REC_LEN: usize = 64;
/// The `'TREL'` payload's own prefix: count + reserved.
pub const RELATIONS_PAYLOAD_PREFIX_LEN: usize = 8;
pub const PLACEMENTS_SECTION_ID: u32 = fourcc("TPLC");
/// One placement lane record, before its target: place, bind, output,
/// reserved, target_len, reserved.
pub const PLACEMENT_REC_LEN: usize = 16;
/// The `'TPLC'` payload's own prefix: count + reserved.
pub const PLACEMENTS_PAYLOAD_PREFIX_LEN: usize = 8;

/// `'TREL'` `owner` — what a relation positions.
pub const RelOwner = enum(u8) {
    section_start = 0,
    section_end = 1,
    cue = 2,
    note = 3,
    keyframe = 4,
    clip = 5,
    /// APPENDED: a placement's `:at`.
    placement = 6,
    /// APPENDED: a formula lane origin's `from` / `until` relation. Both
    /// belong to a lane and name the origin's index.
    origin_from = 7,
    origin_until = 8,
};

/// `'TREL'` `landmark` — what a relation names.
pub const RelLandmark = enum(u8) { section = 0, cue = 1 };

/// `'TREL'` `scope` — where the positioned thing lives.
pub const RelScope = enum(u8) { timeline = 0, phrase = 1 };

/// The whole `'TPPH'` record, before its section-id tail.
pub const PLAYHEAD_LEN: usize = 80;

/// magic + version (8) + count (4).
pub const MAP_HEADER_LEN: usize = 12;
/// `text_start`, `text_end`, `doc_count`.
pub const MAP_RECORD_LEN: usize = 12;
/// One document span: `start`, `end`.
pub const MAP_SPAN_LEN: usize = 8;

/// magic + version (8) + write_count + origin_count.
pub const ORIGINS_HEADER_LEN: usize = 16;
/// One contribution: its span (8), role and edge (2), reserved (2), and
/// the four optional ordinals (16).
pub const ORIGIN_CONTRIBUTION_LEN: usize = 28;
/// One origin record: fixed, with the until fields zero when absent.
pub const ORIGIN_RECORD_LEN: usize = 104;

/// Which producer's list a `'TPDG'` record came from: the document's
/// load, its derivation, or the verb a host called (a plan, an apply, an
/// export, a build — or a zone that could not hold what one produced).
pub const Stage = enum(u8) { document, derivation, operation };

/// Why a position query has no answer — `Playhead.Error`'s two host
/// guards on the wire, and `none` for a real position.
pub const Refusal = enum(u8) {
    none,
    tick_overflow,
    non_finite_time,

    /// `Playhead.Error` without its allocation failure: the two host
    /// guards, the only errors that ARE a refusal.
    pub const Guard = error{ TickOverflow, NonFiniteTime };

    /// The guard `Playhead.at` raised, as this enum spells it. Takes the
    /// two guards and nothing else: running out of memory is not a
    /// refusal (a host sees status 3), so a caller handles
    /// `error.OutOfMemory` first — and the parameter's type is what makes
    /// forgetting to a compile error rather than undefined behaviour.
    pub fn of(err: Guard) Refusal {
        return switch (err) {
            error.TickOverflow => .tick_overflow,
            error.NonFiniteTime => .non_finite_time,
        };
    }
};

/// One list of diagnostics with the stage that produced it — what
/// `encodeDiags` takes, so the blob's records carry their provenance and
/// a host reads one stream in producer order.
pub const DiagSource = struct { stage: Stage, list: *const Diag.List };

// ---------------------------------------------------------------------------
// 'TPDG' — diagnostics out
// ---------------------------------------------------------------------------

/// Exact encoded size of every diagnostic in `sources`. `encodeDiags`
/// into a buffer at least this large never drops a record.
pub fn diagsEncodedLen(sources: []const DiagSource) usize {
    var len: usize = DIAGS_HEADER_LEN;
    for (sources) |src| {
        for (src.list.items()) |d| len += DIAG_RECORD_LEN + d.message.len;
    }
    return len;
}

/// Encode every diagnostic in `sources`, in the order the lists are
/// given and each list in insertion order.
///
/// Total, like pacer's: a record that does not fit is DROPPED and `count`
/// reflects what was written, so a pathological report degrades to a
/// short one rather than to a corrupt blob. Size `dest` with
/// `diagsEncodedLen` when that matters; the wasm zone accepts truncation.
pub fn encodeDiags(sources: []const DiagSource, dest: []u8) []u8 {
    std.debug.assert(dest.len >= DIAGS_HEADER_LEN);
    var pos: usize = DIAGS_HEADER_LEN;
    var count: u32 = 0;
    outer: for (sources) |src| {
        // The read side of `Diag.List`'s contract: every code about to go
        // on the wire is one a decoder with this enum can name.
        src.list.invariants();
        for (src.list.items()) |d| {
            if (!appendDiag(dest, &pos, src.stage, d)) break :outer;
            count += 1;
        }
    }
    std.mem.writeInt(u32, dest[0..4], DIAGS_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], DIAGS_VERSION, .little);
    std.mem.writeInt(u32, dest[8..12], count, .little);
    return dest[0..pos];
}

fn appendDiag(dest: []u8, pos: *usize, stage: Stage, d: Diag.Diagnostic) bool {
    if (dest.len - pos.* < DIAG_RECORD_LEN + d.message.len) return false;
    dest[pos.*] = @intFromEnum(stage);
    dest[pos.* + 1] = @intFromEnum(d.severity);
    std.mem.writeInt(u16, dest[pos.* + 2 ..][0..2], @intFromEnum(d.code), .little);
    std.mem.writeInt(u32, dest[pos.* + 4 ..][0..4], d.span.start, .little);
    std.mem.writeInt(u32, dest[pos.* + 8 ..][0..4], d.span.end, .little);
    std.mem.writeInt(u32, dest[pos.* + 12 ..][0..4], @intCast(d.message.len), .little);
    pos.* += DIAG_RECORD_LEN;
    @memcpy(dest[pos.*..][0..d.message.len], d.message);
    pos.* += d.message.len;
    return true;
}

// ---------------------------------------------------------------------------
// 'TPTL' — the timeline out
// ---------------------------------------------------------------------------

/// Exact encoded size of a derivation's `'TPTL'` blob — the sum a zone
/// sizer and `encodeTimeline`'s own bounds check both read, so the
/// format is stated once.
pub fn timelineEncodedLen(d: *const Derived) usize {
    var len: usize = TIMELINE_HEADER_LEN;
    if (d.map.segments.len > 0)
        len += SECTION_HEADER_LEN + 4 + d.map.segments.len * SEGMENT_REC_LEN;
    if (d.map.meters.len > 0)
        len += SECTION_HEADER_LEN + 4 + d.map.meters.len * METER_REC_LEN;
    if (d.map.bars.len > 0)
        len += SECTION_HEADER_LEN + BARS_PAYLOAD_LEN;
    if (d.sections.len > 0) {
        len += SECTION_HEADER_LEN + 4;
        for (d.sections) |s| len += SECTION_REC_LEN + wireName(s.name).len;
    }
    if (d.cues.len > 0) {
        len += SECTION_HEADER_LEN + 4;
        for (d.cues) |c| len += CUE_REC_LEN + wireName(c.name).len;
    }
    if (d.lanes.len > 0) {
        len += SECTION_HEADER_LEN + 4;
        for (d.lanes) |l| len += LANE_REC_LEN + wireName(l.name).len;
    }
    if (anyCueId(&d.relations)) {
        len += SECTION_HEADER_LEN + 4;
        for (d.relations.cues) |c| len += CUE_ID_REC_LEN + wireName(c.id orelse "").len;
    }
    if (anyUntilEnd(&d.relations)) {
        len += SECTION_HEADER_LEN + 4;
        len += d.relations.sections.len * SECTION_END_REC_LEN;
    }
    const count = relationCount(&d.relations);
    if (count > 0) {
        len += SECTION_HEADER_LEN + RELATIONS_PAYLOAD_PREFIX_LEN + count * RELATION_REC_LEN;
    }
    const placed = placementLaneCount(d);
    if (placed > 0) {
        len += SECTION_HEADER_LEN + PLACEMENTS_PAYLOAD_PREFIX_LEN;
        for (d.lanes) |lane| {
            if (std.meta.activeTag(lane.owner) != .placed) continue;
            len += PLACEMENT_REC_LEN + wireName(lane.target).len;
        }
    }
    return len;
}

/// How many of `d.lanes` are placement lanes — the tail of 'TLAN' and
/// the count 'TPLC' carries.
fn placementLaneCount(d: *const Derived) usize {
    return placementLaneCountFrom(d.lanes);
}

/// The output byte `'TPLC'` spells: 0 none, 1 packet, 2 age.
fn placementOutput(output: ?Doc.EventOutput) u8 {
    const o = output orelse return 0;
    return switch (o) {
        .packet => 1,
        .age => 2,
    };
}

/// Whether any cue carries an `:id` — `'TCID'` rides iff one does.
fn anyCueId(table: *const time.derive.RelationTable) bool {
    for (table.cues) |c| {
        if (c.id != null) return true;
    }
    return false;
}

/// Whether any section closes by `:until` in either spelling — `'TEND'`
/// rides iff one does.
fn anyUntilEnd(table: *const time.derive.RelationTable) bool {
    for (table.sections) |s| {
        if (s.end.rel != null or s.end.until != null) return true;
    }
    return false;
}

/// How a section closes, as `'TEND'` spells it: 0 `:dur` (or the default
/// length), 1 a literal `:until`, 2 a relational `:until`.
fn sectionEndKind(s: time.derive.SectionLandmark) u8 {
    if (s.end.rel != null) return 2;
    if (s.end.until != null) return 1;
    return 0;
}

/// Every relation the table carries — section starts and ends, cues,
/// then content slots — in the order `'TREL'` writes them.
fn relationCount(table: *const time.derive.RelationTable) usize {
    var count: usize = table.content.len;
    for (table.sections) |s| {
        if (s.start.rel != null) count += 1;
        if (s.end.rel != null) count += 1;
    }
    for (table.cues) |c| {
        if (c.at.rel != null) count += 1;
    }
    return count;
}

/// The most bytes a record's `u16` name length can say.
pub const MAX_WIRE_NAME: usize = std.math.maxInt(u16);

/// A name as the wire carries it: whole when its length fits the
/// record's `u16`, else cut to at most `MAX_WIRE_NAME` bytes at a UTF-8
/// boundary (the header says why). Borrowed from `name`. The ONE place a
/// name's wire length is decided — `timelineEncodedLen` and every writer
/// read it, so the sum and the stream cannot disagree.
///
/// The cut backs off a split codepoint: a UTF-8 sequence is at most four
/// bytes, so its lead byte is at most three before the cut. Bytes that
/// are not UTF-8 there (a `.mid` marker is whatever its file says) have
/// no boundary to find, and the cut stays within those three.
pub fn wireName(name: []const u8) []const u8 {
    if (name.len <= MAX_WIRE_NAME) return name;
    var end: usize = MAX_WIRE_NAME;
    // `name[end]` is the first byte cut off; while it continues a
    // sequence, the kept prefix would end inside that sequence.
    for (0..3) |_| {
        if (name[end] & 0xC0 != 0x80) break;
        end -= 1;
    }
    std.debug.assert(end <= MAX_WIRE_NAME);
    return name[0..end];
}

/// Encode a derivation as a `'TPTL'` blob. Never partial: a `dest` that
/// cannot hold the whole thing is `error.BufferTooSmall` and nothing is
/// written, because half a timeline is a wrong timeline (pacer's meta
/// zone degrades to an ABSENT blob for the same reason).
///
/// The header, then one section per non-empty list in the header's
/// fixed order; each section helper takes the offset it starts at and
/// returns the offset after it, so the stream is one straight line of
/// `pos = …` and the sum is checked against `timelineEncodedLen` at the
/// end.
pub fn encodeTimeline(d: *const Derived, dest: []u8) Error![]u8 {
    d.invariants();
    if (dest.len < timelineEncodedLen(d)) return error.BufferTooSmall;

    var pos = writeTimelineHeader(dest, &d.map);
    if (d.map.segments.len > 0) pos = writeSegments(dest, pos, d.map.segments);
    if (d.map.meters.len > 0) pos = writeMeters(dest, pos, d.map.meters);
    if (d.map.bars.len > 0) pos = writeBars(dest, pos, d.map.bars);
    if (d.sections.len > 0) pos = writeSections(dest, pos, d.sections);
    if (d.cues.len > 0) pos = writeCues(dest, pos, d.cues);
    if (d.lanes.len > 0) pos = writeLanes(dest, pos, d.lanes);
    if (anyCueId(&d.relations)) pos = writeCueIds(dest, pos, d.relations.cues);
    if (anyUntilEnd(&d.relations)) pos = writeSectionEnds(dest, pos, d.relations.sections);
    if (relationCount(&d.relations) > 0) pos = writeRelations(dest, pos, &d.relations);
    if (placementLaneCount(d) > 0) pos = writePlacements(dest, pos, d.lanes);

    std.debug.assert(pos == timelineEncodedLen(d));
    return dest[0..pos];
}

/// The fixed header: magic, version, the map's scalars and the reserved
/// bytes zeroed. Returns the offset the section stream starts at.
fn writeTimelineHeader(dest: []u8, map: *const time.TimeMap.TimeMap) usize {
    std.mem.writeInt(u32, dest[0..4], TIMELINE_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], TIMELINE_VERSION, .little);
    std.mem.writeInt(i64, dest[8..16], map.length, .little);
    writeF64(dest[16..24], map.loop_secs);
    dest[24] = @intFromEnum(map.end);
    dest[25] = @intFromBool(map.integral);
    std.mem.writeInt(u16, dest[26..28], 0, .little);
    std.mem.writeInt(u32, dest[28..32], 0, .little);
    return TIMELINE_HEADER_LEN;
}

/// `'TSEG'` at `at`: count × { tick i64, us f64, tps f64, start_sec f64 }.
/// Returns the offset after the section.
fn writeSegments(dest: []u8, at: usize, segments: []const time.TimeMap.Segment) usize {
    var body = openSection(dest, at, SEGMENTS_SECTION_ID, segments.len);
    for (segments) |s| {
        std.mem.writeInt(i64, dest[body..][0..8], s.tick, .little);
        writeF64(dest[body + 8 ..][0..8], s.us);
        writeF64(dest[body + 16 ..][0..8], s.tps);
        writeF64(dest[body + 24 ..][0..8], s.start_sec);
        body += SEGMENT_REC_LEN;
    }
    return closeSection(dest, at, body);
}

/// `'TMET'` at `at`: count × { tick i64, first_bar i64, beats_before i64,
/// n u8, d u8, rsv u8×6 }. Returns the offset after the section.
fn writeMeters(dest: []u8, at: usize, meters: []const time.TimeMap.MeterSeg) usize {
    var body = openSection(dest, at, METERS_SECTION_ID, meters.len);
    for (meters) |m| {
        std.mem.writeInt(i64, dest[body..][0..8], m.tick, .little);
        std.mem.writeInt(i64, dest[body + 8 ..][0..8], m.first_bar, .little);
        std.mem.writeInt(i64, dest[body + 16 ..][0..8], m.beats_before, .little);
        dest[body + 24] = m.n;
        dest[body + 25] = m.d;
        @memset(dest[body + 26 ..][0..6], 0);
        body += METER_REC_LEN;
    }
    return closeSection(dest, at, body);
}

/// `'TBAR'` at `at`: the table's SHAPE — its count and its last start —
/// never its entries (the header says why). Returns the offset after it.
fn writeBars(dest: []u8, at: usize, bars: []const i64) usize {
    std.debug.assert(bars.len > 0);
    const body = at + SECTION_HEADER_LEN;
    std.mem.writeInt(u32, dest[at..][0..4], BARS_SECTION_ID, .little);
    std.mem.writeInt(u32, dest[at + 4 ..][0..4], @intCast(BARS_PAYLOAD_LEN), .little);
    std.mem.writeInt(u32, dest[body..][0..4], @intCast(bars.len), .little);
    std.mem.writeInt(u32, dest[body + 4 ..][0..4], 0, .little);
    std.mem.writeInt(i64, dest[body + 8 ..][0..8], bars[bars.len - 1], .little);
    return body + BARS_PAYLOAD_LEN;
}

/// `'TSEC'` at `at`: count × { at i64, dur i64, name }. Returns the
/// offset after the section.
fn writeSections(dest: []u8, at: usize, sections: []const time.derive.Section) usize {
    var body = openSection(dest, at, SECTIONS_SECTION_ID, sections.len);
    for (sections) |s| {
        std.mem.writeInt(i64, dest[body..][0..8], s.at, .little);
        std.mem.writeInt(i64, dest[body + 8 ..][0..8], s.dur, .little);
        body += writeName(dest, body + 16, s.name) + 16;
    }
    return closeSection(dest, at, body);
}

/// `'TCUE'` at `at`: count × { at i64, name }. Returns the offset after
/// the section.
fn writeCues(dest: []u8, at: usize, cues: []const time.derive.Cue) usize {
    var body = openSection(dest, at, CUES_SECTION_ID, cues.len);
    for (cues) |c| {
        std.mem.writeInt(i64, dest[body..][0..8], c.at, .little);
        body += writeName(dest, body + 8, c.name) + 8;
    }
    return closeSection(dest, at, body);
}

/// `'TLAN'` at `at`: count × the lane record and its name, with the
/// extent (first and last onset tick, both 0 for a lane with none)
/// computed here so a host never walks an onset list. Returns the offset
/// after the section.
fn writeLanes(dest: []u8, at: usize, lanes: []const time.derive.LaneIndex) usize {
    var body = openSection(dest, at, LANES_SECTION_ID, lanes.len);
    for (lanes) |l| {
        const name = wireName(l.name);
        dest[body] = @intFromEnum(l.kind);
        dest[body + 1] = @intFromBool(l.bound);
        std.mem.writeInt(u16, dest[body + 2 ..][0..2], @intCast(name.len), .little);
        std.mem.writeInt(u32, dest[body + 4 ..][0..4], @intCast(l.onsets.len), .little);
        std.mem.writeInt(u32, dest[body + 8 ..][0..4], @intCast(l.steps.len), .little);
        const first: i64 = if (l.onsets.len == 0) 0 else l.onsets[0].tick;
        const last: i64 = if (l.onsets.len == 0) 0 else l.onsets[l.onsets.len - 1].tick;
        std.mem.writeInt(i64, dest[body + 12 ..][0..8], first, .little);
        std.mem.writeInt(i64, dest[body + 20 ..][0..8], last, .little);
        std.mem.writeInt(u32, dest[body + 28 ..][0..4], 0, .little);
        @memcpy(dest[body + LANE_REC_LEN ..][0..name.len], name);
        body += LANE_REC_LEN + name.len;
    }
    return closeSection(dest, at, body);
}

/// `'TCID'` at `at`: count × { id_len u16, rsv u16, id bytes },
/// index-parallel to `'TCUE'`, with `id_len 0` for a cue that has none.
/// Returns the offset after the section.
fn writeCueIds(dest: []u8, at: usize, cues: []const time.derive.CueLandmark) usize {
    var body = openSection(dest, at, CUE_IDS_SECTION_ID, cues.len);
    for (cues) |c| body += writeName(dest, body, c.id orelse "");
    return closeSection(dest, at, body);
}

/// `'TEND'` at `at`: count × { kind u8, rsv u8×3, rsv u32 },
/// index-parallel to `'TSEC'`. Returns the offset after the section.
fn writeSectionEnds(dest: []u8, at: usize, sections: []const time.derive.SectionLandmark) usize {
    var body = openSection(dest, at, SECTION_ENDS_SECTION_ID, sections.len);
    for (sections) |s| {
        @memset(dest[body..][0..SECTION_END_REC_LEN], 0);
        dest[body] = sectionEndKind(s);
        body += SECTION_END_REC_LEN;
    }
    return closeSection(dest, at, body);
}

/// `'TREL'` at `at`: count records in document order — every section's
/// start relation then its end relation, every cue's `:at` relation,
/// then every content slot. Returns the offset after the section.
fn writeRelations(dest: []u8, at: usize, table: *const time.derive.RelationTable) usize {
    const count = relationCount(table);
    std.debug.assert(count > 0);
    var body = at + SECTION_HEADER_LEN;
    std.mem.writeInt(u32, dest[at..][0..4], RELATIONS_SECTION_ID, .little);
    std.mem.writeInt(u32, dest[at + 4 ..][0..4], @intCast(
        RELATIONS_PAYLOAD_PREFIX_LEN + count * RELATION_REC_LEN,
    ), .little);
    std.mem.writeInt(u32, dest[body..][0..4], @intCast(count), .little);
    std.mem.writeInt(u32, dest[body + 4 ..][0..4], 0, .little);
    body += RELATIONS_PAYLOAD_PREFIX_LEN;

    body = writeSectionRelations(dest, body, table);
    body = writeCueRelations(dest, body, table);
    body = writeContentRelations(dest, body, table);

    const expected = at + SECTION_HEADER_LEN + RELATIONS_PAYLOAD_PREFIX_LEN;
    std.debug.assert(body == expected + count * RELATION_REC_LEN);
    return closeSection(dest, at, body);
}

/// `'TPLC'` at `at`: count × { place u32, bind u32, output u8,
/// rsv u8×3, target_len u16, rsv u16, target bytes }, per placement lane
/// in 'TLAN' order. Returns the offset after the section.
fn writePlacements(dest: []u8, at: usize, lanes: []const time.derive.LaneIndex) usize {
    const count = placementLaneCountFrom(lanes);
    std.debug.assert(count > 0);
    var body = at + SECTION_HEADER_LEN;
    var payload = PLACEMENTS_PAYLOAD_PREFIX_LEN + count * PLACEMENT_REC_LEN;
    for (lanes) |lane| {
        if (std.meta.activeTag(lane.owner) != .placed) continue;
        payload += wireName(lane.target).len;
    }
    std.mem.writeInt(u32, dest[at..][0..4], PLACEMENTS_SECTION_ID, .little);
    std.mem.writeInt(u32, dest[at + 4 ..][0..4], @intCast(payload), .little);
    std.mem.writeInt(u32, dest[body..][0..4], @intCast(count), .little);
    std.mem.writeInt(u32, dest[body + 4 ..][0..4], 0, .little);
    body += PLACEMENTS_PAYLOAD_PREFIX_LEN;
    for (lanes) |lane| {
        if (std.meta.activeTag(lane.owner) != .placed) continue;
        const target = wireName(lane.target);
        std.mem.writeInt(u32, dest[body..][0..4], lane.owner.placed.place, .little);
        std.mem.writeInt(u32, dest[body + 4 ..][0..4], lane.owner.placed.bind, .little);
        dest[body + 8] = placementOutput(lane.output);
        @memset(dest[body + 9 ..][0..3], 0);
        std.mem.writeInt(u16, dest[body + 12 ..][0..2], @intCast(target.len), .little);
        std.mem.writeInt(u16, dest[body + 14 ..][0..2], 0, .little);
        @memcpy(dest[body + PLACEMENT_REC_LEN ..][0..target.len], target);
        body += PLACEMENT_REC_LEN + target.len;
    }
    return body;
}

/// `placementLaneCount` over a lane slice, for the writer that has no
/// `Derived`.
fn placementLaneCountFrom(lanes: []const time.derive.LaneIndex) usize {
    var n: usize = 0;
    for (lanes) |lane| {
        if (std.meta.activeTag(lane.owner) == .placed) n += 1;
    }
    return n;
}

/// Every section's start relation then its end relation, at `at`;
/// returns the offset after the last record.
fn writeSectionRelations(dest: []u8, at: usize, table: *const time.derive.RelationTable) usize {
    var body = at;
    for (table.sections, 0..) |s, i| {
        if (s.start.rel) |r| {
            body = writeRelationRecord(dest, body, table, .{
                .tick = s.start.tick,
                .owner = .section_start,
                .rel = r,
                .owner_index = @intCast(i),
                .item_index = std.math.maxInt(u32),
                .phrase_index = std.math.maxInt(u32),
                .scope = .timeline,
            });
        }
        if (s.end.rel) |r| {
            body = writeRelationRecord(dest, body, table, .{
                .tick = s.end.tick,
                .owner = .section_end,
                .rel = r,
                .owner_index = @intCast(i),
                .item_index = std.math.maxInt(u32),
                .phrase_index = std.math.maxInt(u32),
                .scope = .timeline,
            });
        }
    }
    return body;
}

/// Every cue's `:at` relation, at `at`; returns the offset after the last
/// record.
fn writeCueRelations(dest: []u8, at: usize, table: *const time.derive.RelationTable) usize {
    var body = at;
    for (table.cues, 0..) |c, i| {
        if (c.at.rel) |r| {
            body = writeRelationRecord(dest, body, table, .{
                .tick = c.at.tick,
                .owner = .cue,
                .rel = r,
                .owner_index = @intCast(i),
                .item_index = std.math.maxInt(u32),
                .phrase_index = std.math.maxInt(u32),
                .scope = .timeline,
            });
        }
    }
    return body;
}

/// Every content slot a relation placed, at `at`, in
/// `Derived.relations.content`'s order; returns the offset after the last
/// record.
fn writeContentRelations(dest: []u8, at: usize, table: *const time.derive.RelationTable) usize {
    var body = at;
    for (table.content) |slot| {
        body = writeRelationRecord(dest, body, table, .{
            .tick = slot.tick,
            .owner = switch (slot.kind) {
                .note => .note,
                .keyframe => .keyframe,
                .clip => .clip,
                .place => .placement,
                .origin_from => .origin_from,
                .origin_until => .origin_until,
            },
            .rel = slot.rel,
            .owner_index = switch (slot.owner) {
                .lane => |lane| @intCast(lane),
                .phrase => |p| @intCast(p.lane),
                .place => |place| @intCast(place),
            },
            .item_index = switch (slot.kind) {
                .place => std.math.maxInt(u32),
                else => @intCast(slot.index),
            },
            .phrase_index = switch (slot.owner) {
                .lane, .place => std.math.maxInt(u32),
                .phrase => |p| @intCast(p.phrase),
            },
            .scope = switch (slot.owner) {
                .lane, .place => .timeline,
                .phrase => .phrase,
            },
        });
    }
    return body;
}

/// One `'TREL'` record: the fields a relation landed, at `at`; returns
/// the offset after it. A relation the table cannot name — a value built
/// by hand, never a loaded document — writes `0xffffffff` as its
/// landmark index rather than a wrong one.
fn writeRelationRecord(
    dest: []u8,
    at: usize,
    table: *const time.derive.RelationTable,
    rec: struct {
        tick: i64,
        owner: RelOwner,
        rel: time.Relations.Relation,
        owner_index: u32,
        item_index: u32,
        phrase_index: u32,
        scope: RelScope,
    },
) usize {
    const rel = rec.rel;
    const landmark: RelLandmark = if (rel.edge.namesCue()) .cue else .section;
    const landmark_index = switch (landmark) {
        .cue => cueIndex(table, rel.target),
        .section => sectionIndex(table, rel.target),
    };
    const off = rel.offset;
    std.mem.writeInt(i64, dest[at..][0..8], rec.tick, .little);
    dest[at + 8] = @intFromEnum(rec.owner);
    dest[at + 9] = @intFromEnum(rel.edge);
    dest[at + 10] = @intFromEnum(landmark);
    dest[at + 11] = @intFromEnum(rec.scope);
    dest[at + 12] = if (off) |lit| @intFromEnum(lit.unit) else 0xff;
    @memset(dest[at + 13 ..][0..3], 0);
    writeF64(dest[at + 16 ..][0..8], if (off) |lit| lit.value else 0);
    std.mem.writeInt(u32, dest[at + 24 ..][0..4], rec.owner_index, .little);
    std.mem.writeInt(u32, dest[at + 28 ..][0..4], rec.item_index, .little);
    std.mem.writeInt(u32, dest[at + 32 ..][0..4], rec.phrase_index, .little);
    std.mem.writeInt(u32, dest[at + 36 ..][0..4], landmark_index, .little);
    writeSpan(dest, at + 40, rel.span);
    writeSpan(dest, at + 48, rel.target_span);
    writeSpan(dest, at + 56, rel.offset_span);
    return at + RELATION_REC_LEN;
}

/// The first section declared under `name`, as the index a host reads;
/// `0xffffffff` when no form declares it (the table's own rule).
fn sectionIndex(table: *const time.derive.RelationTable, name: []const u8) u32 {
    for (table.sections, 0..) |s, i| {
        if (std.mem.eql(u8, s.name, name)) return @intCast(i);
    }
    return std.math.maxInt(u32);
}

/// The first cue declared under `id`, as the index a host reads;
/// `0xffffffff` when no form declares it.
fn cueIndex(table: *const time.derive.RelationTable, id: []const u8) u32 {
    for (table.cues, 0..) |c, i| {
        const declared = c.id orelse continue;
        if (std.mem.eql(u8, declared, id)) return @intCast(i);
    }
    return std.math.maxInt(u32);
}

/// `[start u32][end u32]` at `at` — a span as the wire carries it.
fn writeSpan(dest: []u8, at: usize, span: Diag.Span) void {
    std.mem.writeInt(u32, dest[at..][0..4], span.start, .little);
    std.mem.writeInt(u32, dest[at + 4 ..][0..4], span.end, .little);
}


/// Write a section's frame header and its `[count u32]` at `at`, and
/// hand back the offset its first record starts at. `payload_len` is
/// filled in by `closeSection`, which is what lets a variable-width
/// section be written in one pass.
fn openSection(dest: []u8, at: usize, id: u32, count: usize) usize {
    std.mem.writeInt(u32, dest[at..][0..4], id, .little);
    std.mem.writeInt(u32, dest[at + SECTION_HEADER_LEN ..][0..4], @intCast(count), .little);
    return at + SECTION_HEADER_LEN + 4;
}

/// Close the section `openSection` opened at `at`: the payload ran from
/// just after the frame header to `end`, which is returned as the offset
/// the next section starts at.
fn closeSection(dest: []u8, at: usize, end: usize) usize {
    std.debug.assert(end >= at + SECTION_HEADER_LEN + 4);
    const payload_len = end - at - SECTION_HEADER_LEN;
    std.mem.writeInt(u32, dest[at + 4 ..][0..4], @intCast(payload_len), .little);
    return end;
}

/// `[name_len u16][rsv u16][name bytes]` at `at`, the name as
/// `wireName` cuts it; returns the bytes written. A name is as long as a
/// document or a file makes it, and the `u16` is the wire's, so the cut
/// is here and not an assumption about the input.
fn writeName(dest: []u8, at: usize, full: []const u8) usize {
    const name = wireName(full);
    std.mem.writeInt(u16, dest[at..][0..2], @intCast(name.len), .little);
    std.mem.writeInt(u16, dest[at + 2 ..][0..2], 0, .little);
    @memcpy(dest[at + 4 ..][0..name.len], name);
    return 4 + name.len;
}

fn writeF64(dest: *[8]u8, x: f64) void {
    std.mem.writeInt(u64, dest, @bitCast(x), .little);
}

// ---------------------------------------------------------------------------
// 'TPMP', the position map out
// ---------------------------------------------------------------------------

/// Exact encoded size of a position map: the header, then per record its
/// fixed part and its document spans. The sum `encodeMap`'s own bounds
/// check reads too, so the format is stated once.
pub fn mapEncodedLen(map: []const exporter.MapEntry) usize {
    var len: usize = MAP_HEADER_LEN;
    for (map) |e| len += MAP_RECORD_LEN + e.doc.len * MAP_SPAN_LEN;
    return len;
}

/// Encode a position map as a `'TPMP'` blob. Never partial: a `dest`
/// that cannot hold the whole thing is `error.BufferTooSmall` and
/// nothing is written, because half a map is a wrong map.
pub fn encodeMap(map: []const exporter.MapEntry, dest: []u8) Error![]u8 {
    if (dest.len < mapEncodedLen(map)) return error.BufferTooSmall;

    std.mem.writeInt(u32, dest[0..4], MAP_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], MAP_VERSION, .little);
    std.mem.writeInt(u32, dest[8..12], @intCast(map.len), .little);
    var off: usize = MAP_HEADER_LEN;
    for (map) |e| {
        std.mem.writeInt(u32, dest[off..][0..4], e.text.start, .little);
        std.mem.writeInt(u32, dest[off + 4 ..][0..4], e.text.end, .little);
        std.mem.writeInt(u32, dest[off + 8 ..][0..4], @intCast(e.doc.len), .little);
        off += MAP_RECORD_LEN;
        for (e.doc) |d| {
            std.mem.writeInt(u32, dest[off..][0..4], d.start, .little);
            std.mem.writeInt(u32, dest[off + 4 ..][0..4], d.end, .little);
            off += MAP_SPAN_LEN;
        }
    }
    std.debug.assert(off == mapEncodedLen(map));
    return dest[0..off];
}

// ---------------------------------------------------------------------------
// 'TPOR', the origins companion out
// ---------------------------------------------------------------------------

/// Exact encoded size of `origins`: the header, each write's fixed part
/// and contributions, and every fixed origin record. The sum the encoder's
/// bounds check reads too, so the format is stated once.
pub fn originsEncodedLen(origins: *const exporter.Origins) usize {
    var len: usize = ORIGINS_HEADER_LEN;
    for (origins.writes) |w| len += 8 + w.contributions.len * ORIGIN_CONTRIBUTION_LEN;
    len += origins.origins.len * ORIGIN_RECORD_LEN;
    return len;
}

/// Encode the companion as a `'TPOR'` blob. Never partial: a `dest` that
/// cannot hold the whole thing is `error.BufferTooSmall` and nothing is
/// written, because half a companion is a wrong one.
pub fn encodeOrigins(origins: *const exporter.Origins, dest: []u8) Error![]u8 {
    if (dest.len < originsEncodedLen(origins)) return error.BufferTooSmall;

    std.mem.writeInt(u32, dest[0..4], ORIGINS_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], ORIGINS_VERSION, .little);
    std.mem.writeInt(u32, dest[8..12], @intCast(origins.writes.len), .little);
    std.mem.writeInt(u32, dest[12..16], @intCast(origins.origins.len), .little);
    var off: usize = ORIGINS_HEADER_LEN;
    for (origins.writes) |w| {
        std.mem.writeInt(u32, dest[off..][0..4], w.entry, .little);
        std.mem.writeInt(u32, dest[off + 4 ..][0..4], @intCast(w.contributions.len), .little);
        off += 8;
        for (w.contributions) |c| {
            std.mem.writeInt(u32, dest[off..][0..4], c.span.start, .little);
            std.mem.writeInt(u32, dest[off + 4 ..][0..4], c.span.end, .little);
            dest[off + 8] = @intFromEnum(c.role);
            dest[off + 9] = if (c.edge) |e| @intFromEnum(e) else 0xff;
            std.mem.writeInt(u16, dest[off + 10 ..][0..2], 0, .little);
            writeOptU32(dest, off + 12, c.place);
            writeOptU32(dest, off + 16, c.bind);
            writeOptU32(dest, off + 20, c.child);
            writeOptU32(dest, off + 24, c.repeat);
            off += ORIGIN_CONTRIBUTION_LEN;
        }
    }
    for (origins.origins) |o| {
        writeOriginRecord(dest, off, o);
        off += ORIGIN_RECORD_LEN;
    }
    std.debug.assert(off == originsEncodedLen(origins));
    return dest[0..off];
}

/// An optional ordinal as the wire carries it: the value, or 0xffffffff.
fn writeOptU32(dest: []u8, at: usize, value: ?u32) void {
    std.mem.writeInt(u32, dest[at..][0..4], value orelse std.math.maxInt(u32), .little);
}

/// One fixed `'TPOR'` origin record at `at`.
fn writeOriginRecord(dest: []u8, at: usize, o: exporter.OriginRecord) void {
    std.mem.writeInt(u32, dest[at..][0..4], o.lane, .little);
    dest[at + 4] = @intFromEnum(o.kind);
    dest[at + 5] = @intFromEnum(o.outside);
    dest[at + 6] = @intFromBool(o.until != null);
    dest[at + 7] = 0;
    writeLandmark(dest, at + 8, o.from);
    if (o.until) |u| {
        writeLandmark(dest, at + 56, u);
    } else {
        @memset(dest[at + 56 ..][0..48], 0);
    }
}

/// One landmark's fixed 48 bytes at `at`: tick, edge, reserved, then its
/// four spans. The until half reuses the same layout at its own offset.
fn writeLandmark(dest: []u8, at: usize, lm: exporter.score.Landmark) void {
    std.mem.writeInt(i64, dest[at..][0..8], lm.tick, .little);
    dest[at + 8] = @intFromEnum(lm.edge);
    @memset(dest[at + 9 ..][0..7], 0);
    writeSpan(dest, at + 16, lm.form);
    writeSpan(dest, at + 24, lm.target);
    writeSpan(dest, at + 32, lm.offset);
    writeSpan(dest, at + 40, lm.declaration);
}

// ---------------------------------------------------------------------------
// 'TPPH' — one playhead out
// ---------------------------------------------------------------------------

/// Exact encoded size of one position: the fixed record and its
/// section-id tail.
pub fn playheadEncodedLen(pos: Playhead.Position) usize {
    return PLAYHEAD_LEN + wireSections(pos).len * 4;
}

/// The section ids a record carries: all of them, or the first 65 535
/// when more sections than its `u16` count can say overlap the tick (the
/// header's `section_count`). Sections may overlap, so the count is the
/// document's and not a thing any reader bounds. Borrowed from `pos`.
pub fn wireSections(pos: Playhead.Position) []const u32 {
    return pos.section_ids[0..@min(pos.section_ids.len, std.math.maxInt(u16))];
}

/// Encode one position. Never partial — see `encodeTimeline`.
pub fn encodePlayhead(pos: Playhead.Position, dest: []u8) Error![]u8 {
    if (dest.len < playheadEncodedLen(pos)) return error.BufferTooSmall;
    const ids = wireSections(pos);

    var flags: u8 = 0;
    if (pos.prev_cue != null) flags |= 1;
    if (pos.next_cue != null) flags |= 2;
    if (pos.order_row != null) flags |= 4;

    std.mem.writeInt(u32, dest[0..4], PLAYHEAD_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], PLAYHEAD_VERSION, .little);
    std.mem.writeInt(i64, dest[8..16], pos.tick, .little);
    std.mem.writeInt(i64, dest[16..24], pos.bar, .little);
    std.mem.writeInt(i64, dest[24..32], pos.beat, .little);
    std.mem.writeInt(i64, dest[32..40], pos.sub_ticks, .little);
    writeF64(dest[40..48], pos.seconds_into_bar);
    dest[48] = flags;
    dest[49] = @intFromEnum(Refusal.none);
    std.mem.writeInt(u16, dest[50..52], @intCast(ids.len), .little);
    std.mem.writeInt(u32, dest[52..56], pos.prev_cue orelse 0, .little);
    std.mem.writeInt(u32, dest[56..60], pos.next_cue orelse 0, .little);
    const orow = pos.order_row orelse no_tracker_position;
    std.mem.writeInt(u32, dest[60..64], @intCast(orow.order), .little);
    std.mem.writeInt(u32, dest[64..68], @intCast(orow.row), .little);
    std.mem.writeInt(u32, dest[68..72], 0, .little);
    std.mem.writeInt(i64, dest[72..80], @intCast(orow.tick_in_row), .little);
    for (ids, 0..) |id, i| {
        std.mem.writeInt(u32, dest[PLAYHEAD_LEN + i * 4 ..][0..4], id, .little);
    }
    return dest[0..playheadEncodedLen(pos)];
}

/// Encode a refused position: the guard, and zero everywhere else. A
/// host reads `refused` first and never looks at a tick nobody could
/// answer for.
pub fn encodeRefusal(why: Refusal, dest: []u8) Error![]u8 {
    std.debug.assert(why != .none);
    if (dest.len < PLAYHEAD_LEN) return error.BufferTooSmall;
    @memset(dest[0..PLAYHEAD_LEN], 0);
    std.mem.writeInt(u32, dest[0..4], PLAYHEAD_MAGIC, .little);
    std.mem.writeInt(u32, dest[4..8], PLAYHEAD_VERSION, .little);
    dest[49] = @intFromEnum(why);
    return dest[0..PLAYHEAD_LEN];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A minimal section-stream reader, for the tests alone: the ids in the
/// order they were emitted, with each payload's slice. The JS glue is
/// the real decoder; this is what lets a test assert the stream's shape
/// without trusting it.
const Walked = struct {
    ids: [16]u32 = @splat(0),
    payloads: [16][]const u8 = @splat(&.{}),
    len: usize = 0,

    fn of(blob: []const u8) Walked {
        var self: Walked = .{};
        var off: usize = TIMELINE_HEADER_LEN;
        while (off < blob.len) {
            const id = std.mem.readInt(u32, blob[off..][0..4], .little);
            const plen = std.mem.readInt(u32, blob[off + 4 ..][0..4], .little);
            self.ids[self.len] = id;
            self.payloads[self.len] = blob[off + SECTION_HEADER_LEN ..][0..plen];
            self.len += 1;
            off += SECTION_HEADER_LEN + plen;
        }
        return self;
    }

    fn find(self: Walked, id: u32) ?[]const u8 {
        for (self.ids[0..self.len], self.payloads[0..self.len]) |got, payload| {
            if (got == id) return payload;
        }
        return null;
    }
};

/// One document with something in every list: two tempo segments, a
/// section, a cue whose name needs escaping, and a lane with two onsets.
const two_segment_doc =
    \\(timeline :title "TprAbi" :length 4bar)
    \\
    \\(tempo-point :at 0bar :us 500000)
    \\(tempo-point :at 1bar :us 400000)
    \\
    \\(section :name intro :at 0bar :dur 2bar)
    \\(cue :name "drop \"one\"" :at 1bar)
    \\
    \\(lane :name flash :kind notes :target flash
    \\  (note :at 0bar :dur 1b :key 36 :vel 110)
    \\  (note :at 1bar :dur 1b :key 38 :vel 90))
;

/// A document carrying every relation shape the wire has: a section
/// closed by a relation and one by a literal `:until` (and one by
/// `:dur`), cue ids with a cue that has none, and a note, a keyframe and
/// a clip placed on landmarks.
const relation_doc =
    \\(timeline :title "relations" :length 8bar)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0q :sig [4 4])
    \\(cue :id accent :name "Drum accent" :at 2b)
    \\(cue :name "unnamed" :at (at-cue accent 2b))
    \\(section :name wide :at 0b :until (start close))
    \\(section :name close :at 4b :until 8b)
    \\(section :name chorus :at 8b :dur 8b)
    \\(lane :name glow :kind curve
    \\  (keyframe :at (start chorus -1b) :value 0.5)
    \\  (keyframe :at 9b :value 1))
    \\(lane :name hit :kind notes
    \\  (note :at (at-cue accent 1q) :dur 0.25b :key 60 :vel 100))
    \\(lane :name fill :kind notes
    \\  (clip :phrase jump :at (end close -1b) :repeat 2))
    \\(phrase :name jump :length 2b
    \\  (lane :name launch :kind notes
    \\    (note :at 0b :dur 0.25b :key 62 :vel 90)))
;

/// One `'TREL'` field, by its offset in the 64-byte record.
fn relU32(payload: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, payload[off..][0..4], .little);
}

/// One `'TREL'` tick.
fn relI64(payload: []const u8, off: usize) i64 {
    return std.mem.readInt(i64, payload[off..][0..8], .little);
}

/// Whether a blob carries a given section — the absence assertion the
/// presence rules need.
fn hasSection(blob: []const u8, id: u32) bool {
    return Walked.of(blob).find(id) != null;
}

fn deriveDoc(gpa: std.mem.Allocator, source: [:0]const u8) !struct {
    result: @import("doc/fromSjon.zig").Result,
    derived: Derived,
} {
    var result = try time_test_support.load(gpa, source);
    errdefer result.deinit();
    const derived = try time.derive.derive(gpa, &result.doc);
    return .{ .result = result, .derived = derived };
}

test "TprAbi: the magics are four-character codes read little-endian" {
    // A hex dump of any of the three reads left to right, which is the
    // one property a host debugging a blob needs from a magic.
    try testing.expectEqualStrings(
        "TPDG",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, DIAGS_MAGIC))),
    );
    try testing.expectEqualStrings(
        "TPTL",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, TIMELINE_MAGIC))),
    );
    try testing.expectEqualStrings(
        "TPPH",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, PLAYHEAD_MAGIC))),
    );
    try testing.expectEqualStrings(
        "TPMP",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, MAP_MAGIC))),
    );
    try testing.expectEqualStrings(
        "TSEG",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, SEGMENTS_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TMET",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, METERS_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TBAR",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, BARS_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TSEC",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, SECTIONS_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TCUE",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, CUES_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TLAN",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, LANES_SECTION_ID))),
    );
    try testing.expectEqualStrings(
        "TPLC",
        &@as([4]u8, @bitCast(std.mem.nativeToLittle(u32, PLACEMENTS_SECTION_ID))),
    );
}

test "TprAbi: 'TPTL' — the header, then the six sections in emission order" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    try testing.expectEqual(timelineEncodedLen(&d), blob.len);

    try testing.expectEqual(TIMELINE_MAGIC, std.mem.readInt(u32, blob[0..4], .little));
    try testing.expectEqual(TIMELINE_VERSION, std.mem.readInt(u32, blob[4..8], .little));
    try testing.expectEqual(d.map.length, std.mem.readInt(i64, blob[8..16], .little));
    try testing.expectEqual(
        @as(u64, @bitCast(d.map.loop_secs)),
        std.mem.readInt(u64, blob[16..24], .little),
    );
    try testing.expectEqual(@intFromEnum(d.map.end), blob[24]);
    try testing.expectEqual(@intFromBool(d.map.integral), blob[25]);

    // The stream is in the header's fixed order, every section present
    // exactly once, and nothing else.
    const walked: Walked = .of(blob);
    try testing.expectEqualSlices(u32, &.{
        SEGMENTS_SECTION_ID,
        METERS_SECTION_ID,
        BARS_SECTION_ID,
        SECTIONS_SECTION_ID,
        CUES_SECTION_ID,
        LANES_SECTION_ID,
    }, walked.ids[0..walked.len]);

    const segs = walked.find(SEGMENTS_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, segs[0..4], .little));
    try testing.expectEqual(
        @as(u64, @bitCast(d.map.segments[1].tps)),
        std.mem.readInt(u64, segs[4 + SEGMENT_REC_LEN + 16 ..][0..8], .little),
    );

    const bars = walked.find(BARS_SECTION_ID).?;
    try testing.expectEqual(BARS_PAYLOAD_LEN, bars.len);
    try testing.expectEqual(
        @as(u32, @intCast(d.map.bars.len)),
        std.mem.readInt(u32, bars[0..4], .little),
    );
    try testing.expectEqual(
        d.map.bars[d.map.bars.len - 1],
        std.mem.readInt(i64, bars[8..16], .little),
    );

    // A cue's name rides as bytes, so a `"` the author escaped in the
    // document is one byte here and the escaping is the reader's job.
    const cues = walked.find(CUES_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, cues[0..4], .little));
    const name_len = std.mem.readInt(u16, cues[12..14], .little);
    try testing.expectEqualStrings("drop \"one\"", cues[16..][0..name_len]);

    // The lane index carries the extent, not the onsets.
    const lanes = walked.find(LANES_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, lanes[0..4], .little));
    try testing.expectEqual(@intFromEnum(Doc.LaneKind.notes), lanes[4]);
    try testing.expectEqual(@as(u8, 0), lanes[5]); // not bound
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, lanes[8..12], .little));
    try testing.expectEqual(
        d.lanes[0].onsets[0].tick,
        std.mem.readInt(i64, lanes[16..24], .little),
    );
    try testing.expectEqual(
        d.lanes[0].onsets[1].tick,
        std.mem.readInt(i64, lanes[24..32], .little),
    );
    try testing.expectEqualStrings("flash", lanes[4 + LANE_REC_LEN ..][0..5]);
}

test "TprAbi: 'TPTL' — a list with nothing in it has no section at all" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, "(timeline :length 1bar)");
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);

    // Segments, meters and bars a document always has; sections, cues
    // and lanes this one has none of, and an absent section is how the
    // blob says so (an empty one would be a second spelling).
    const walked: Walked = .of(blob);
    try testing.expectEqualSlices(u32, &.{
        SEGMENTS_SECTION_ID,
        METERS_SECTION_ID,
        BARS_SECTION_ID,
    }, walked.ids[0..walked.len]);
}

test "TprAbi: 'TPTL' — cue ids, section ends and relations follow 'TLAN'" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, relation_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    try testing.expectEqual(timelineEncodedLen(&d), blob.len);

    // The three new sections ride after the lane index, in their own
    // fixed order, and nothing else was added.
    const walked: Walked = .of(blob);
    try testing.expectEqualSlices(u32, &.{
        SEGMENTS_SECTION_ID,
        METERS_SECTION_ID,
        BARS_SECTION_ID,
        SECTIONS_SECTION_ID,
        CUES_SECTION_ID,
        LANES_SECTION_ID,
        CUE_IDS_SECTION_ID,
        SECTION_ENDS_SECTION_ID,
        RELATIONS_SECTION_ID,
    }, walked.ids[0..walked.len]);

    // 'TCID' is index-parallel to 'TCUE': a cue with no `:id` still has
    // its record, with `id_len 0`.
    const ids = walked.find(CUE_IDS_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 2), relU32(ids, 0));
    try testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, ids[4..6], .little));
    try testing.expectEqualStrings("accent", ids[8..14]);
    const second_cue = 4 + 4 + 6;
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, ids[second_cue..][0..2], .little));
    try testing.expectEqual(second_cue + 4, ids.len);

    // 'TEND': one 8-byte kind per section — relational `:until`, literal
    // `:until`, then `:dur`.
    const ends = walked.find(SECTION_ENDS_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 3), relU32(ends, 0));
    try testing.expectEqual(@as(u8, 2), ends[4]);
    try testing.expectEqual(@as(u8, 1), ends[4 + SECTION_END_REC_LEN]);
    try testing.expectEqual(@as(u8, 0), ends[4 + 2 * SECTION_END_REC_LEN]);
    // The reserved tail of a record is zeroed, never garbage.
    for (ends[5 .. 4 + SECTION_END_REC_LEN]) |b| try testing.expectEqual(@as(u8, 0), b);

    // 'TREL': document order — `wide`'s end relation, the named cue's
    // `:at` relation, then the keyframe, the note and the clip, with
    // every field the host reads.
    const rels = walked.find(RELATIONS_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 5), relU32(rels, 0));
    try testing.expectEqual(@as(u32, 0), relU32(rels, 4));
    const records = rels[8..];
    try testing.expectEqual(5 * RELATION_REC_LEN, records.len);

    const wide = records[0..RELATION_REC_LEN];
    try testing.expectEqual(4 * time.Grid.TPQ, relI64(wide, 0));
    try testing.expectEqual(@intFromEnum(RelOwner.section_end), wide[8]);
    try testing.expectEqual(@intFromEnum(time.Relations.Edge.start), wide[9]);
    try testing.expectEqual(@intFromEnum(RelLandmark.section), wide[10]);
    try testing.expectEqual(@intFromEnum(RelScope.timeline), wide[11]);
    try testing.expectEqual(@as(u8, 0xff), wide[12]); // no offset written
    try testing.expectEqual(@as(u32, 0), relU32(wide, 24)); // wide
    try testing.expectEqual(std.math.maxInt(u32), relU32(wide, 28)); // no item
    try testing.expectEqual(std.math.maxInt(u32), relU32(wide, 32)); // no phrase
    try testing.expectEqual(@as(u32, 1), relU32(wide, 36)); // close
    try testing.expectEqualStrings(
        "(start close)",
        relation_doc[relU32(wide, 40)..relU32(wide, 44)],
    );
    try testing.expectEqualStrings(
        "close",
        relation_doc[relU32(wide, 48)..relU32(wide, 52)],
    );
    try testing.expectEqual(@as(u32, 0), relU32(wide, 56)); // no offset token
    try testing.expectEqual(@as(u32, 0), relU32(wide, 60));

    const cue = records[RELATION_REC_LEN..][0..RELATION_REC_LEN];
    try testing.expectEqual(4 * time.Grid.TPQ, relI64(cue, 0));
    try testing.expectEqual(@intFromEnum(RelOwner.cue), cue[8]);
    try testing.expectEqual(@intFromEnum(time.Relations.Edge.at_cue), cue[9]);
    try testing.expectEqual(@intFromEnum(RelLandmark.cue), cue[10]);
    try testing.expectEqual(@intFromEnum(time.Pos.Unit.b), cue[12]);
    try testing.expectEqual(@as(u32, 1), relU32(cue, 24)); // second cue
    try testing.expectEqual(std.math.maxInt(u32), relU32(cue, 28)); // no item
    try testing.expectEqual(@as(u32, 0), relU32(cue, 36)); // cue accent
    try testing.expectEqualStrings(
        "accent",
        relation_doc[relU32(cue, 48)..relU32(cue, 52)],
    );

    const glow = records[2 * RELATION_REC_LEN ..][0..RELATION_REC_LEN];
    try testing.expectEqual(7 * time.Grid.TPQ, relI64(glow, 0));
    try testing.expectEqual(@intFromEnum(RelOwner.keyframe), glow[8]);
    try testing.expectEqual(@intFromEnum(time.Pos.Unit.b), glow[12]);
    try testing.expectEqual(@as(u32, 0), relU32(glow, 24)); // lane glow
    try testing.expectEqual(@as(u32, 0), relU32(glow, 28)); // first keyframe
    try testing.expectEqual(@as(u32, 2), relU32(glow, 36)); // chorus
    try testing.expectEqual(
        @as(u64, @bitCast(@as(f64, -1))),
        std.mem.readInt(u64, glow[16..24], .little),
    );

    const hit = records[3 * RELATION_REC_LEN ..][0..RELATION_REC_LEN];
    try testing.expectEqual(2 * time.Grid.TPQ + time.Grid.TPQ, relI64(hit, 0));
    try testing.expectEqual(@intFromEnum(RelOwner.note), hit[8]);
    try testing.expectEqual(@intFromEnum(time.Relations.Edge.at_cue), hit[9]);
    try testing.expectEqual(@intFromEnum(RelLandmark.cue), hit[10]);
    try testing.expectEqual(@intFromEnum(time.Pos.Unit.q), hit[12]);
    try testing.expectEqual(@as(u32, 1), relU32(hit, 24)); // lane hit
    try testing.expectEqual(@as(u32, 0), relU32(hit, 36)); // cue accent

    const clip = records[4 * RELATION_REC_LEN ..][0..RELATION_REC_LEN];
    try testing.expectEqual(7 * time.Grid.TPQ, relI64(clip, 0));
    try testing.expectEqual(@intFromEnum(RelOwner.clip), clip[8]);
    try testing.expectEqual(@intFromEnum(time.Relations.Edge.end), clip[9]);
    try testing.expectEqual(@as(u32, 2), relU32(clip, 24)); // lane fill
    try testing.expectEqual(@as(u32, 1), relU32(clip, 36)); // close
}

test "TprAbi: 'TPTL' — each relation section rides only when it has something to carry" {
    const gpa = testing.allocator;
    {
        // A cue id alone: 'TCID' and nothing after it.
        var loaded = try deriveDoc(
            gpa,
            "(timeline :length 4bar)\n(cue :id a :name \"x\" :at 1b)\n",
        );
        defer loaded.result.deinit();
        var d = loaded.derived;
        defer d.deinit();
        const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
        defer gpa.free(buf);
        const blob = try encodeTimeline(&d, buf);
        try testing.expect(hasSection(blob, CUE_IDS_SECTION_ID));
        try testing.expect(!hasSection(blob, SECTION_ENDS_SECTION_ID));
        try testing.expect(!hasSection(blob, RELATIONS_SECTION_ID));
    }
    {
        // A literal `:until` alone: 'TEND' and nothing else.
        var loaded = try deriveDoc(
            gpa,
            "(timeline :length 4bar)\n(section :name a :at 0b :until 2b)\n",
        );
        defer loaded.result.deinit();
        var d = loaded.derived;
        defer d.deinit();
        const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
        defer gpa.free(buf);
        const blob = try encodeTimeline(&d, buf);
        try testing.expect(!hasSection(blob, CUE_IDS_SECTION_ID));
        try testing.expect(hasSection(blob, SECTION_ENDS_SECTION_ID));
        try testing.expect(!hasSection(blob, RELATIONS_SECTION_ID));
    }
    {
        // A content relation under a `:dur` section: 'TREL' alone.
        var loaded = try deriveDoc(
            gpa,
            "(timeline :length 4bar)\n" ++
                "(section :name a :at 0b :dur 4b)\n" ++
                "(lane :name glow :kind curve (keyframe :at (start a) :value 1))\n",
        );
        defer loaded.result.deinit();
        var d = loaded.derived;
        defer d.deinit();
        const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
        defer gpa.free(buf);
        const blob = try encodeTimeline(&d, buf);
        try testing.expect(!hasSection(blob, CUE_IDS_SECTION_ID));
        try testing.expect(!hasSection(blob, SECTION_ENDS_SECTION_ID));
        try testing.expect(hasSection(blob, RELATIONS_SECTION_ID));
    }
}

test "TprAbi: 'TPTL' — one byte short is a refusal, never a partial blob" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const exact = timelineEncodedLen(&d);
    const buf = try gpa.alloc(u8, exact);
    defer gpa.free(buf);
    @memset(buf, 0xaa);
    try testing.expectError(error.BufferTooSmall, encodeTimeline(&d, buf[0 .. exact - 1]));
    // Nothing was written: half a timeline is a wrong timeline.
    for (buf) |b| try testing.expectEqual(@as(u8, 0xaa), b);

    // The same claim with all three relation sections on the wire: the
    // size is one statement, so the last byte is refused like any other.
    var related = try deriveDoc(gpa, relation_doc);
    defer related.result.deinit();
    var r = related.derived;
    defer r.deinit();
    const exact_r = timelineEncodedLen(&r);
    const buf_r = try gpa.alloc(u8, exact_r);
    defer gpa.free(buf_r);
    @memset(buf_r, 0xaa);
    try testing.expectError(error.BufferTooSmall, encodeTimeline(&r, buf_r[0 .. exact_r - 1]));
    for (buf_r) |b| try testing.expectEqual(@as(u8, 0xaa), b);
}

test "TprAbi: 'TPTL' — a 70 000-byte cue name rides cut at a UTF-8 boundary, never wrapped" {
    // A `(cue :name …)` is a string in a document the doc zone holds a
    // megabyte of, so a name past the record's u16 length is INPUT, and
    // `tpr_load` → `tpr_timeline` reaches this encoder with it. Every
    // character is `é` (two bytes), so the 65 535-byte cut lands inside
    // one and backs off to the boundary before it.
    const gpa = testing.allocator;
    const name = try gpa.alloc(u8, 70_000);
    defer gpa.free(name);
    for (0..35_000) |i| @memcpy(name[2 * i ..][0..2], "é");
    const source = try std.fmt.allocPrintSentinel(
        gpa,
        "(timeline :length 1bar)\n(cue :name \"{s}\" :at 0bar)\n",
        .{name},
        0,
    );
    defer gpa.free(source);

    var loaded = try deriveDoc(gpa, source);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();
    try testing.expectEqual(@as(usize, 70_000), d.cues[0].name.len);

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    try testing.expectEqual(buf.len, blob.len);

    const cues = Walked.of(blob).find(CUES_SECTION_ID).?;
    const name_len = std.mem.readInt(u16, cues[12..14], .little);
    try testing.expectEqual(@as(u16, 65_534), name_len);
    const cut = cues[16..][0..name_len];
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
    try testing.expectEqualSlices(u8, name[0..name_len], cut);
}

test "TprAbi.wireName: whole when it fits, and a cut backs off at most three bytes" {
    const gpa = testing.allocator;
    try testing.expectEqualStrings("flash", wireName("flash"));

    const long = try gpa.alloc(u8, MAX_WIRE_NAME + 8);
    defer gpa.free(long);
    // ASCII: every byte is a boundary, so the cut is the ceiling itself.
    @memset(long, 'x');
    try testing.expectEqual(MAX_WIRE_NAME, wireName(long).len);
    // Not UTF-8 at all — continuation bytes as far as the eye can see, as
    // a `.mid` marker may be: there is no boundary to find, and the
    // back-off stops at its bound rather than walking the name.
    @memset(long, 0x80);
    try testing.expectEqual(MAX_WIRE_NAME - 3, wireName(long).len);
}

test "TprAbi: 'TPPH' — past 65 535 overlapping sections the tail carries the first 65 535" {
    // Sections may overlap, so how many hold one tick is the document's
    // number; the record's count is a u16, and a native host encoding
    // into its own buffer (not the wasm's 4 KiB zone) reaches this.
    const gpa = testing.allocator;
    const ids = try gpa.alloc(u32, 70_000);
    defer gpa.free(ids);
    for (ids, 0..) |*id, i| id.* = @intCast(i);
    const pos: Playhead.Position = .{
        .tick = 0,
        .bar = 0,
        .beat = 0,
        .sub_ticks = 0,
        .seconds_into_bar = 0,
        .section_ids = ids,
        .prev_cue = null,
        .next_cue = null,
        .order_row = null,
    };

    const buf = try gpa.alloc(u8, playheadEncodedLen(pos));
    defer gpa.free(buf);
    try testing.expectEqual(PLAYHEAD_LEN + 65_535 * 4, buf.len);
    const blob = try encodePlayhead(pos, buf);
    try testing.expectEqual(@as(u16, 65_535), std.mem.readInt(u16, blob[50..52], .little));
    const last = blob[PLAYHEAD_LEN + 65_534 * 4 ..][0..4];
    try testing.expectEqual(@as(u32, 65_534), std.mem.readInt(u32, last, .little));
}

test "TprAbi: 'TPPH' — one position, its flags and its section-id tail" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    var pos = try Playhead.atTick(gpa, &d, 184504320);
    defer pos.deinit(gpa);

    var buf: [PLAYHEAD_LEN + 64]u8 = undefined;
    const blob = try encodePlayhead(pos, &buf);
    try testing.expectEqual(playheadEncodedLen(pos), blob.len);
    try testing.expectEqual(PLAYHEAD_MAGIC, std.mem.readInt(u32, blob[0..4], .little));
    try testing.expectEqual(pos.tick, std.mem.readInt(i64, blob[8..16], .little));
    try testing.expectEqual(pos.bar, std.mem.readInt(i64, blob[16..24], .little));
    try testing.expectEqual(pos.beat, std.mem.readInt(i64, blob[24..32], .little));
    try testing.expectEqual(pos.sub_ticks, std.mem.readInt(i64, blob[32..40], .little));
    try testing.expectEqual(
        @as(u64, @bitCast(pos.seconds_into_bar)),
        std.mem.readInt(u64, blob[40..48], .little),
    );
    // One cue at 1bar, and the playhead is on it: prev present, next not.
    try testing.expectEqual(@as(u8, 1), blob[48]);
    try testing.expectEqual(@intFromEnum(Refusal.none), blob[49]);
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, blob[52..56], .little));
    // The intro section is [0bar, 2bar), so the tail carries its index.
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, blob[50..52], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, blob[PLAYHEAD_LEN..][0..4], .little));
}

test "TprAbi: 'TPPH' — a refused clock carries the guard and nothing else" {
    var buf: [PLAYHEAD_LEN]u8 = @splat(0xaa);
    const blob = try encodeRefusal(.non_finite_time, &buf);
    try testing.expectEqual(PLAYHEAD_LEN, blob.len);
    try testing.expectEqual(PLAYHEAD_MAGIC, std.mem.readInt(u32, blob[0..4], .little));
    try testing.expectEqual(@intFromEnum(Refusal.non_finite_time), blob[49]);
    try testing.expectEqual(@as(i64, 0), std.mem.readInt(i64, blob[8..16], .little));
    try testing.expectEqual(@as(u8, 0), blob[48]);
    try testing.expectEqual(Refusal.tick_overflow, Refusal.of(error.TickOverflow));
    try testing.expectEqual(Refusal.non_finite_time, Refusal.of(error.NonFiniteTime));
    try testing.expectError(
        error.BufferTooSmall,
        encodeRefusal(.tick_overflow, buf[0 .. PLAYHEAD_LEN - 1]),
    );
}

test "TprAbi: 'TPDG' — pacer's layout, tempura's codes, three severities" {
    const gpa = testing.allocator;
    var load_diags: Diag.List = .init(gpa);
    defer load_diags.deinit();
    try load_diags.add(.anchor_unavailable, .err, .{ .start = 7, .end = 19 }, "no resolver", .{});
    var derive_diags: Diag.List = .init(gpa);
    defer derive_diags.deinit();
    try derive_diags.add(
        .tick_overflow,
        .warning,
        .{ .start = 0, .end = 0 },
        "past the ceiling",
        .{},
    );
    try derive_diags.add(.smpte_tempo_ignored, .info, .{ .start = 1, .end = 2 }, "smpte", .{});

    const sources = [_]DiagSource{
        .{ .stage = .document, .list = &load_diags },
        .{ .stage = .derivation, .list = &derive_diags },
    };
    const buf = try gpa.alloc(u8, diagsEncodedLen(&sources));
    defer gpa.free(buf);
    const blob = encodeDiags(&sources, buf);
    try testing.expectEqual(diagsEncodedLen(&sources), blob.len);

    try testing.expectEqual(DIAGS_MAGIC, std.mem.readInt(u32, blob[0..4], .little));
    try testing.expectEqual(DIAGS_VERSION, std.mem.readInt(u32, blob[4..8], .little));
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, blob[8..12], .little));

    // Record 0: the document stage, an error, the code's ordinal, the span.
    var off: usize = DIAGS_HEADER_LEN;
    try testing.expectEqual(@intFromEnum(Stage.document), blob[off]);
    try testing.expectEqual(@intFromEnum(Diag.Severity.err), blob[off + 1]);
    try testing.expectEqual(
        @intFromEnum(Diag.Code.anchor_unavailable),
        std.mem.readInt(u16, blob[off + 2 ..][0..2], .little),
    );
    try testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, blob[off + 4 ..][0..4], .little));
    try testing.expectEqual(@as(u32, 19), std.mem.readInt(u32, blob[off + 8 ..][0..4], .little));
    const msg_len = std.mem.readInt(u32, blob[off + 12 ..][0..4], .little);
    try testing.expectEqualStrings("no resolver", blob[off + DIAG_RECORD_LEN ..][0..msg_len]);
    off += DIAG_RECORD_LEN + msg_len;

    // Records 1 and 2: the derivation stage, a warning then an info —
    // the third severity pacer's layout has no spelling for.
    try testing.expectEqual(@intFromEnum(Stage.derivation), blob[off]);
    try testing.expectEqual(@intFromEnum(Diag.Severity.warning), blob[off + 1]);
    off += DIAG_RECORD_LEN + std.mem.readInt(u32, blob[off + 12 ..][0..4], .little);
    try testing.expectEqual(@intFromEnum(Diag.Severity.info), blob[off + 1]);
}

test "TprAbi: 'TPDG' — a record that does not fit is dropped, and the count says so" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    try diags.add(.tick_overflow, .err, .{ .start = 0, .end = 0 }, "first", .{});
    try diags.add(.tick_overflow, .err, .{ .start = 0, .end = 0 }, "second", .{});

    const sources = [_]DiagSource{.{ .stage = .operation, .list = &diags }};
    // Room for the header and the first record alone.
    var buf: [DIAGS_HEADER_LEN + DIAG_RECORD_LEN + 5]u8 = undefined;
    const blob = encodeDiags(&sources, &buf);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, blob[8..12], .little));
    try testing.expectEqual(DIAGS_HEADER_LEN + DIAG_RECORD_LEN + 5, blob.len);
    try testing.expectEqualStrings("first", blob[DIAGS_HEADER_LEN + DIAG_RECORD_LEN ..][0..5]);
}

test "TprAbi: 'TPMP', the header, then one record per mapped position" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var derived = loaded.derived;
    defer derived.deinit();
    var score = try exporter.exportScore(gpa, &loaded.result.doc, &derived, &.{}, .{});
    defer score.deinit();
    try testing.expect(score.map.len > 0);

    const buf = try gpa.alloc(u8, mapEncodedLen(score.map));
    defer gpa.free(buf);
    const blob = try encodeMap(score.map, buf);
    try testing.expectEqual(buf.len, blob.len);
    try testing.expectEqual(MAP_MAGIC, std.mem.readInt(u32, blob[0..4], .little));
    try testing.expectEqual(MAP_VERSION, std.mem.readInt(u32, blob[4..8], .little));
    try testing.expectEqual(
        @as(u32, @intCast(score.map.len)),
        std.mem.readInt(u32, blob[8..12], .little),
    );

    // Every record: the text span, the doc count, then the doc spans, in
    // the map's own order.
    var off: usize = MAP_HEADER_LEN;
    for (score.map) |e| {
        try testing.expectEqual(e.text.start, std.mem.readInt(u32, blob[off..][0..4], .little));
        try testing.expectEqual(
            e.text.end,
            std.mem.readInt(u32, blob[off + 4 ..][0..4], .little),
        );
        try testing.expectEqual(
            @as(u32, @intCast(e.doc.len)),
            std.mem.readInt(u32, blob[off + 8 ..][0..4], .little),
        );
        off += MAP_RECORD_LEN;
        for (e.doc) |d| {
            try testing.expectEqual(d.start, std.mem.readInt(u32, blob[off..][0..4], .little));
            try testing.expectEqual(
                d.end,
                std.mem.readInt(u32, blob[off + 4 ..][0..4], .little),
            );
            off += MAP_SPAN_LEN;
        }
    }
    try testing.expectEqual(blob.len, off);
}

test "TprAbi: 'TPMP', one byte short is a refusal, never a partial blob" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var derived = loaded.derived;
    defer derived.deinit();
    var score = try exporter.exportScore(gpa, &loaded.result.doc, &derived, &.{}, .{});
    defer score.deinit();

    const exact = mapEncodedLen(score.map);
    const buf = try gpa.alloc(u8, exact);
    defer gpa.free(buf);
    @memset(buf, 0xaa);
    try testing.expectError(error.BufferTooSmall, encodeMap(score.map, buf[0 .. exact - 1]));
    for (buf) |b| try testing.expectEqual(@as(u8, 0xaa), b);
}

/// The companion's fixture: one placement on a relation and two formula
/// lanes, one `since` and one `progress` — every field of every record.
const origins_doc: [:0]const u8 =
    \\(timeline :title "origins" :length 8bar :end hold)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0q :sig [4 4])
    \\(cue :id accent :name "Drum accent" :at 2b)
    \\(section :name close :at 4b :until 8b)
    \\(lane :name call-time :kind formula :target callAge :expr (since (at-cue accent)))
    \\(lane :name push :kind formula :target pushAmt
    \\  :expr (progress (start close) (end close) :outside extend))
    \\(phrase :name jump :length 2b
    \\  (lane :name launch :kind notes
    \\    (note :at 0b :dur 0.25b :key 60 :vel 100)))
    \\(place :phrase jump :at (start close -1b) :repeat 2
    \\  (bind :lane launch :target jumpPacket))
;

/// One contribution as the test decoder reads it.
const DecodedContribution = struct {
    span: Diag.Span,
    role: u8,
    edge: u8,
    place: ?u32,
    bind: ?u32,
    child: ?u32,
    repeat: ?u32,
};

/// One write as the test decoder reads it.
const DecodedWrite = struct {
    entry: u32,
    contributions: []DecodedContribution,
};

/// One origin record as the test decoder reads it.
const DecodedOrigin = struct {
    lane: u32,
    kind: u8,
    outside: u8,
    has_until: bool,
    from_tick: i64,
    from_edge: u8,
    from_form: Diag.Span,
    from_target: Diag.Span,
    from_offset: Diag.Span,
    from_decl: Diag.Span,
    until_tick: i64,
    until_edge: u8,
    until_form: Diag.Span,
    until_target: Diag.Span,
    until_offset: Diag.Span,
    until_decl: Diag.Span,
};

/// A minimal `'TPOR'` reader, for the tests alone: the JS glue is the
/// real decoder; this is what lets a test assert the round trip without
/// trusting the encoder's own field order.
fn decodeOriginsForTest(arena: std.mem.Allocator, blob: []const u8) !struct {
    writes: []DecodedWrite,
    origins: []DecodedOrigin,
} {
    const dv = struct {
        fn readU32(b: []const u8, off: usize) u32 {
            return std.mem.readInt(u32, b[off..][0..4], .little);
        }
        fn readI64(b: []const u8, off: usize) i64 {
            return std.mem.readInt(i64, b[off..][0..8], .little);
        }
        fn span(b: []const u8, off: usize) Diag.Span {
            return .{ .start = readU32(b, off), .end = readU32(b, off + 4) };
        }
        fn optional(x: u32) ?u32 {
            return if (x == std.math.maxInt(u32)) null else x;
        }
    };
    try testing.expectEqual(ORIGINS_MAGIC, dv.readU32(blob, 0));
    try testing.expectEqual(ORIGINS_VERSION, dv.readU32(blob, 4));
    const write_count = dv.readU32(blob, 8);
    const origin_count = dv.readU32(blob, 12);
    var off: usize = ORIGINS_HEADER_LEN;
    const writes = try arena.alloc(DecodedWrite, write_count);
    for (writes) |*w| {
        w.entry = dv.readU32(blob, off);
        const count = dv.readU32(blob, off + 4);
        off += 8;
        w.contributions = try arena.alloc(DecodedContribution, count);
        for (w.contributions) |*c| {
            c.span = dv.span(blob, off);
            c.role = blob[off + 8];
            c.edge = blob[off + 9];
            c.place = dv.optional(dv.readU32(blob, off + 12));
            c.bind = dv.optional(dv.readU32(blob, off + 16));
            c.child = dv.optional(dv.readU32(blob, off + 20));
            c.repeat = dv.optional(dv.readU32(blob, off + 24));
            off += ORIGIN_CONTRIBUTION_LEN;
        }
    }
    const origins = try arena.alloc(DecodedOrigin, origin_count);
    for (origins) |*o| {
        const at = off;
        o.lane = dv.readU32(blob, at);
        o.kind = blob[at + 4];
        o.outside = blob[at + 5];
        o.has_until = blob[at + 6] != 0;
        o.from_tick = dv.readI64(blob, at + 8);
        o.from_edge = blob[at + 16];
        o.from_form = dv.span(blob, at + 24);
        o.from_target = dv.span(blob, at + 32);
        o.from_offset = dv.span(blob, at + 40);
        o.from_decl = dv.span(blob, at + 48);
        o.until_tick = dv.readI64(blob, at + 56);
        o.until_edge = blob[at + 64];
        o.until_form = dv.span(blob, at + 72);
        o.until_target = dv.span(blob, at + 80);
        o.until_offset = dv.span(blob, at + 88);
        o.until_decl = dv.span(blob, at + 96);
        off += ORIGIN_RECORD_LEN;
    }
    try testing.expectEqual(blob.len, off);
    return .{ .writes = writes, .origins = origins };
}

test "TprAbi: 'TPOR', the header, then a write per entry and the origin records" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, origins_doc);
    defer loaded.result.deinit();
    var derived = loaded.derived;
    defer derived.deinit();
    var score = try exporter.exportScore(gpa, &loaded.result.doc, &derived, &.{}, .{});
    defer score.deinit();
    try testing.expectEqual(@as(usize, 0), score.diags.items().len);
    try testing.expect(score.origins.writes.len > 0);
    try testing.expectEqual(@as(usize, 2), score.origins.origins.len);

    const buf = try gpa.alloc(u8, originsEncodedLen(&score.origins));
    defer gpa.free(buf);
    const blob = try encodeOrigins(&score.origins, buf);
    try testing.expectEqual(buf.len, blob.len);
    try testing.expectEqualStrings("TPOR", blob[0..4]);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const got = try decodeOriginsForTest(arena_state.allocator(), blob);

    // Round trip: every write, in order, with its entry and every field.
    try testing.expectEqual(score.origins.writes.len, got.writes.len);
    for (score.origins.writes, got.writes) |want, have| {
        try testing.expectEqual(want.entry, have.entry);
        try testing.expectEqual(want.contributions.len, have.contributions.len);
        for (want.contributions, have.contributions) |wc, hc| {
            try testing.expectEqual(wc.span, hc.span);
            try testing.expectEqual(@intFromEnum(wc.role), hc.role);
            try testing.expectEqual(
                if (wc.edge) |e| @as(u8, @intFromEnum(e)) else 0xff,
                hc.edge,
            );
            try testing.expectEqual(wc.place, hc.place);
            try testing.expectEqual(wc.bind, hc.bind);
            try testing.expectEqual(wc.child, hc.child);
            try testing.expectEqual(wc.repeat, hc.repeat);
        }
    }

    // The placed writes name placement 0, binding 0, child 0 and both
    // repeats; the origin records name their lane and both ends.
    var repeats: [2]bool = @splat(false);
    for (got.writes) |w| {
        for (w.contributions) |c| {
            if (c.role != @intFromEnum(@as(exporter.score.Role, .note))) continue;
            try testing.expectEqual(@as(?u32, 0), c.place);
            try testing.expectEqual(@as(?u32, 0), c.bind);
            try testing.expectEqual(@as(?u32, 0), c.child);
            repeats[c.repeat.?] = true;
        }
    }
    try testing.expectEqualSlices(bool, &.{ true, true }, &repeats);
    try testing.expectEqual(@as(u8, 1), got.origins[1].kind);
    try testing.expectEqual(@as(u8, 1), got.origins[1].outside);
    try testing.expect(got.origins[1].has_until);
    try testing.expectEqual(
        @as(i64, 4 * time.Grid.TPQ),
        got.origins[1].from_tick,
    );
    try testing.expectEqual(
        @as(i64, 8 * time.Grid.TPQ),
        got.origins[1].until_tick,
    );
}

test "TprAbi: 'TPOR', one byte short is a refusal, never a partial blob" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, origins_doc);
    defer loaded.result.deinit();
    var derived = loaded.derived;
    defer derived.deinit();
    var score = try exporter.exportScore(gpa, &loaded.result.doc, &derived, &.{}, .{});
    defer score.deinit();

    const exact = originsEncodedLen(&score.origins);
    const buf = try gpa.alloc(u8, exact);
    defer gpa.free(buf);
    @memset(buf, 0xaa);
    try testing.expectError(
        error.BufferTooSmall,
        encodeOrigins(&score.origins, buf[0 .. exact - 1]),
    );
    for (buf) |b| try testing.expectEqual(@as(u8, 0xaa), b);
}

test "TprAbi: 'TREL' — a placement and an origin's ends ride like a keyframe's relation" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, origins_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    const trel = Walked.of(blob).find(RELATIONS_SECTION_ID).?;
    const count = relU32(trel, 0);
    // One placement and three origin edges (a `since` and a `progress`'s
    // two): no section, cue or lane content above is relational here.
    try testing.expectEqual(@as(u32, 4), count);
    try testing.expectEqual(RELATIONS_PAYLOAD_PREFIX_LEN + count * RELATION_REC_LEN, trel.len);

    // The placement: owner 6, owner_index 0, item_index 0xffffffff, tick
    // 3b, and the relation form's own span.
    const place = trel[RELATIONS_PAYLOAD_PREFIX_LEN..];
    try testing.expectEqual(@intFromEnum(RelOwner.placement), place[8]);
    try testing.expectEqual(@as(u32, 0), relU32(place, 24));
    try testing.expectEqual(std.math.maxInt(u32), relU32(place, 28));
    try testing.expectEqual(@as(i64, 3 * time.Grid.TPQ), relI64(place, 0));
    try testing.expectEqualStrings(
        "(start close -1b)",
        origins_doc[relU32(place, 40)..relU32(place, 44)],
    );

    // The origins: lane 0's `from`, then lane 1's `from` and `until`,
    // index-parallel to `Doc.lanes`.
    const from0 = trel[RELATIONS_PAYLOAD_PREFIX_LEN + RELATION_REC_LEN ..];
    try testing.expectEqual(@intFromEnum(RelOwner.origin_from), from0[8]);
    try testing.expectEqual(@as(u32, 0), relU32(from0, 24));
    try testing.expectEqual(@as(u32, 0), relU32(from0, 28));
    try testing.expectEqual(@as(i64, 2 * time.Grid.TPQ), relI64(from0, 0));
    const from1 = trel[RELATIONS_PAYLOAD_PREFIX_LEN + 2 * RELATION_REC_LEN ..];
    try testing.expectEqual(@intFromEnum(RelOwner.origin_from), from1[8]);
    try testing.expectEqual(@as(u32, 1), relU32(from1, 24));
    const until1 = trel[RELATIONS_PAYLOAD_PREFIX_LEN + 3 * RELATION_REC_LEN ..];
    try testing.expectEqual(@intFromEnum(RelOwner.origin_until), until1[8]);
    try testing.expectEqual(@as(u32, 1), relU32(until1, 24));
    try testing.expectEqual(@as(i64, 8 * time.Grid.TPQ), relI64(until1, 0));
}

test "TprAbi: 'TREL' — a document with no placement or origin keeps its records" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, relation_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    const trel = Walked.of(blob).find(RELATIONS_SECTION_ID).?;
    // Exactly the five relations the fixture always had: no appended
    // owner ever appears, so the bytes did not grow.
    const count = relU32(trel, 0);
    try testing.expectEqual(@as(u32, 5), count);
    try testing.expectEqual(RELATIONS_PAYLOAD_PREFIX_LEN + count * RELATION_REC_LEN, trel.len);
    for (0..count) |i| {
        const at = RELATIONS_PAYLOAD_PREFIX_LEN + i * RELATION_REC_LEN;
        try testing.expect(trel[at + 8] <= @intFromEnum(RelOwner.clip));
    }
    try testing.expect(!hasSection(blob, PLACEMENTS_SECTION_ID));
}

/// A placement document for the 'TPLC' tests: two binds, the events one
/// on the packet target and the curve one on `recall`.
const placement_doc: [:0]const u8 =
    \\(timeline :length 8b :end hold)
    \\(tempo-point :at 0q :us 500000)
    \\(meter-point :at 0bar :sig [4 4])
    \\(phrase :name jump :length 4b
    \\  (lane :name launch :kind events
    \\    (event :at 0b))
    \\  (lane :name return-home :kind curve
    \\    (keyframe :at 0b :value 0 :ease hold)))
    \\(place :phrase jump :at 0b :repeat 1
    \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
    \\  (bind :lane return-home :target recall))
;

test "TprAbi: 'TPLC' — the placement lanes follow the last section, bind by bind" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, placement_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    try testing.expectEqual(timelineEncodedLen(&d), blob.len);

    const walked: Walked = .of(blob);
    try testing.expectEqual(PLACEMENTS_SECTION_ID, walked.ids[walked.len - 1]);
    // 'TLAN' lists the declared lanes first and the placement lanes
    // after them; the document declares none, so the two placements are
    // the whole index.
    const lanes = walked.find(LANES_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 2), relU32(lanes, 0));

    const plc = walked.find(PLACEMENTS_SECTION_ID).?;
    try testing.expectEqual(@as(u32, 2), relU32(plc, 0));
    try testing.expectEqual(@as(u32, 0), relU32(plc, 4));
    const first = plc[PLACEMENTS_PAYLOAD_PREFIX_LEN..];
    try testing.expectEqual(@as(u32, 0), relU32(first, 0)); // place 0
    try testing.expectEqual(@as(u32, 0), relU32(first, 4)); // bind 0
    try testing.expectEqual(@as(u8, 1), first[8]); // packet
    try testing.expectEqual(@as(u16, 10), std.mem.readInt(u16, first[12..14], .little));
    try testing.expectEqualStrings("jumpPacket", first[PLACEMENT_REC_LEN..][0..10]);
    const second = first[PLACEMENT_REC_LEN + 10 ..];
    try testing.expectEqual(@as(u32, 0), relU32(second, 0));
    try testing.expectEqual(@as(u32, 1), relU32(second, 4));
    try testing.expectEqual(@as(u8, 0), second[8]); // no output
    try testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, second[12..14], .little));
    try testing.expectEqualStrings("recall", second[PLACEMENT_REC_LEN..][0..6]);
}

test "TprAbi: 'TPLC' — a legacy derivation has no placement section" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, two_segment_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const buf = try gpa.alloc(u8, timelineEncodedLen(&d));
    defer gpa.free(buf);
    const blob = try encodeTimeline(&d, buf);
    try testing.expect(!hasSection(blob, PLACEMENTS_SECTION_ID));
    // The legacy section list, unchanged: the new section is absent, not
    // an empty one.
    const walked: Walked = .of(blob);
    try testing.expectEqualSlices(u32, &.{
        SEGMENTS_SECTION_ID,
        METERS_SECTION_ID,
        BARS_SECTION_ID,
        SECTIONS_SECTION_ID,
        CUES_SECTION_ID,
        LANES_SECTION_ID,
    }, walked.ids[0..walked.len]);
}

test "TprAbi: 'TPLC' — one byte short is a refusal" {
    const gpa = testing.allocator;
    var loaded = try deriveDoc(gpa, placement_doc);
    defer loaded.result.deinit();
    var d = loaded.derived;
    defer d.deinit();

    const exact = timelineEncodedLen(&d);
    const buf = try gpa.alloc(u8, exact - 1);
    defer gpa.free(buf);
    try testing.expectError(error.BufferTooSmall, encodeTimeline(&d, buf));
}
