//! tempura's one diagnostic vocabulary.
//!
//! Every producer — the schema bridge, the format cores, the timing walk,
//! the edit engine, the exporters, the residue — reports through `Code`,
//! and every host decodes one enum. Validation failures are diagnostics on
//! a successfully returned value (collection over abort, the SJON
//! discipline), never errors: user input is never asserted on.
//!
//! ## Append-only, from E3
//!
//! A code's ORDINAL is the wire: it rides in the `'TPDG'` blob (pacer's
//! `'PACD'` layout) and in the CLI's JSON. Append at the END, never
//! reorder, never remove, never rename — `Diag.Code` freezes at E3
//! together with the residue payloads and the wasm exports (plan 04,
//! plan 10). The two tests at the bottom of this file are the gate, and
//! `zig build audit-diagnostics` refuses a code no test names.
//!
//! Severity is orthogonal to the code: the same condition can be an error
//! in one context and a warning in another (an inexact division refuses a
//! build and merely annotates a dump), so the producer chooses it.

const std = @import("std");
const testing = std.testing;

/// What went wrong, as a stable u16 that crosses every boundary.
///
/// Grouped by the part that raises it, in the order the parts were
/// planned; the grouping is documentation, the ORDER is the contract.
pub const Code = enum(u16) {
    // ---- positions, the grid, the maps (P103, plan 03) ----
    unit_required,
    position_not_integer,
    position_negative,
    tick_overflow,
    tempo_map_invalid,
    meter_map_invalid,
    meter_off_bar,
    conductor_conflict,

    // ---- the document: structure, anchors, addresses (P102, plan 02) ----
    timeline_duplicate,
    anchor_missing,
    anchor_dump_duplicate,
    anchor_conflict,
    anchor_mismatch,
    anchor_unavailable,
    address_invalid,
    bound_lane_has_content,
    bound_kind_invalid,
    note_overlap,
    clip_lane_missing,
    clip_nested,
    phrase_lane_bound,
    passthrough_conducts,
    scene_duplicate,
    passthrough_preferred_native,
    it_field_not_materialized,
    division_inexact,
    smpte_tempo_ignored,

    // ---- the SMF core (P100, plan 05) ----
    smf_format2,
    smf_bad_header,
    smf_ntrks_mismatch,
    smf_chunk_truncated,
    smf_track_truncated,
    smf_unknown_chunk,
    smf_riff_unwrapped,
    smf_running_status_across_meta,
    smf_set_tempo_zero,
    vlq_too_long,
    at_not_monotone,
    end_of_track_missing,
    end_of_track_early,
    ppq_rescale_inexact,
    note_retrigger,
    ease_hint_mismatch,

    // ---- the IT core and its timing walk (P101, plan 06) ----
    it_bad_magic,
    it_truncated,
    it_count_exceeds_spec,
    it_history_flag_without_block,
    it_pattern_rows_out_of_range,
    it_command_unknown,
    it_pattern_too_large,
    it_sample_extent_truncated,
    it_parapointer_out_of_range,
    it_message_encoding_lossy,
    it_no_instrument,
    walk_runaway,

    // ---- the residue (P104, plan 04) ----
    residue_only,
    residue_stale,
    residue_version,
    residue_newer_kept,
    residue_corrupt,
    residue_partial,
    residue_tail_truncated,

    // ---- the edit engine (P105, plan 07) ----
    edit_target_bound,
    edit_would_duplicate,
    edit_overlap,
    edit_off_bar,
    edit_pattern_shared,
    edit_range_empty,
    edit_inexact,
    edit_readonly_passthrough,

    // ---- the exporters (P106, plan 08) ----
    export_bpm_out_of_range,
    export_meter_unsupported,
    render_inexact,
    render_cc_missing,
    render_format_promoted,
    render_channels_exhausted,
    render_polyphony_exceeded,
    tempo_inexact,
    build_cross_kind,

    // ---- appended after the E0 seeding, in landing order ----

    /// SMF: a byte where an event's status was due is one no track may
    /// carry — a data byte with no running status in effect, or a system
    /// common / real-time status (`F1`..`F6`, `F8`..`FE`) a file has no
    /// room for. The reader keeps the prefix it parsed (P100, plan 05).
    smf_status_invalid,

    /// A foreign SJON diagnostic, carried through verbatim. The document
    /// bridge validates against the preloaded manifests and every
    /// complaint the SCHEMA raises belongs to SJON's own code space, not
    /// to this one — so it rides across under one tempura code, keeping
    /// SJON's rendered text as its message and SJON's span. tempura never
    /// re-spells a rule the manifest already says (`src/doc/`, plan 02).
    sjon_diagnostic,

    /// The document has no `(timeline …)` root, or one that is not its
    /// FIRST root — `timeline_duplicate`'s sibling for the other half of
    /// plan 02's "once, first". A head-set counts a form's children and
    /// not a document's roots, so both halves are host checks.
    timeline_missing,

    /// A `(note :key …)` string that is not a note name: a letter A-G,
    /// any number of `#` or `b`, then the octave (`"C4"` is 60, the midi
    /// set's convention, midi 02). The manifest types the slot as a
    /// string and says the spelling is checked host-side, so this is
    /// where a typo names the octave it could not read (plan 02,
    /// "(note …)").
    note_key_invalid,

    /// Two `(lane …)` forms share a `:name`. A lane's name is unique
    /// across the timeline's lanes — it is what a `(clip …)` matches a
    /// phrase's lane by, so a second one makes the match ambiguous
    /// (plan 02, "(lane …)"). A form's own shape cannot see a sibling,
    /// so this is a host check like `scene_duplicate` beside it.
    lane_duplicate,

    /// The residue could not encode the document's timeline tier: the
    /// tree is past one of SJON's Binary IR limits (`MAX_NODES`,
    /// `MAX_COMMENTS_PER_NODE`, `MAX_STRING_LENGTH`, the depth cap —
    /// `SJON/docs/LANGUAGE.md` §10.6), so there is no essence to carry
    /// and the file would hold only what its own format can say. The
    /// reader's counterpart is `residue_corrupt`; this one is the
    /// WRITER's, raised by `pack` and restated by a carrier handed an
    /// empty essence (plan 04, "What the residue is").
    residue_unencodable,

    /// `export-score`: a notes lane carries more onsets than pacer's
    /// parked `:at`-list cap of 1 000. Every onset is still emitted —
    /// plan 08's rule is that a trigger keeps them all — so this is the
    /// warning that says the score is past the size pacer's own plans
    /// budgeted for (plan 08, "The key budget", item 4).
    export_onset_budget,

    /// `export-score`: a curve lane printed more keys than
    /// `--max-keys-per-track`, the per-track share of pacer's
    /// `MAX_KEYS = 4096`. A bound lane has already been through both
    /// budget stages and a native one is never simplified at all, so the
    /// keys stand and the count is reported (plan 08, "The key budget",
    /// item 3).
    export_key_budget,

    /// `export-score`: the tempo map needs more than pacer's
    /// `MAX_TEMPO_SEGMENTS = 512` even after coalescing everything
    /// within `--tempo-eps` — a per-tick slide over a whole song. The
    /// score drops its `(tempo …)` table and prints every position in
    /// SECONDS instead, so the piece still sounds right while its bar
    /// and beat lanes run on the transport's one tempo (plan 08,
    /// "Transport and tempo"; the it set's 09 fallback).
    export_tempo_budget,

    /// `(it/midi …)`: a macro that cannot cross between the module's
    /// 4896-byte block and the document. On dump, a slot whose text is
    /// not printable ASCII (0x20..0x7E up to its NUL) has no spelling
    /// the document can carry losslessly, so it is left out and named,
    /// and reads back empty. On build, a `(macro …)` whose name is none
    /// of the 153 slots, whose body is past 32 characters (cut to 32)
    /// or holds a byte outside that range (left empty), or that spells
    /// a slot a second time (the later body stands). The volume column's
    /// `it_command_unknown` is the same shape for a pattern cell (plan
    /// 06, "The binary model").
    it_midi_macro_invalid,

    /// `export-score`: the resolved timeline length is zero. Empty
    /// documents remain valid, but pacer requires a positive transport
    /// duration; the author must give this export a positive `:length`.
    export_zero_length,

    /// An `f` position whose frame lands on no tick start: the instant
    /// `N · den / num` seconds sits between two ticks of the grid this
    /// document's tempo map makes, so the one clock seam floors it and
    /// the floored tick STANDS — never a wrap, never a round to nearest
    /// (plan 03, "Positions"). A WARNING in the literal direction, where
    /// the author can re-spell; the printer direction raises nothing and
    /// falls through to `bar` / `q` / `t` — the `Pos.spell` read-back
    /// precedent.
    frame_inexact,

    /// An `f` position on a document that declares no `:fps`. There is no
    /// default rate — a default would silently re-time every frame
    /// document, the same silent guess `unit_required` exists to refuse —
    /// so the value the caller asked for is not usable as asked for: an
    /// ERR, the position is not placed, and the document still loads
    /// (plan 03, "Positions").
    frame_rate_missing,

    /// A section whose END lands before its start: `:until 8b` on a
    /// section that opens at `16b`, or a `:until (start …)` that resolves
    /// the same way. The window is kept EMPTY — its duration is 0 — and
    /// the document still loads. The one bound a relation can break that
    /// a literal never could: a `:dur` is a length and is never negative
    /// (`TimeMap.durationTicks`), so only the end-anchored spelling has
    /// two positions to disagree (plan 02, "(section …)"; Tide slice 1).
    bounds_reversed,

    /// A relation's OFFSET this build does not resolve, said at the offset
    /// token: a `bar`, `s` or `f` offset (bars, elapsed units and
    /// variable-meter traversal are deferred until each is tested on its
    /// own), or a `b` offset whose landing crosses a meter change — a
    /// beat is only one length inside the meter it starts in. An ERR: the
    /// slot the relation positions is not placed. `q`, `t` and `b` are
    /// resolved, across any tempo change in a fixed meter (Tide slice 1).
    offset_unsupported,

    /// A relation that is not a well-formed `(start …)`, `(end …)` or
    /// `(at-cue …)`, or that is written where no relation may be. The
    /// ARITY the schema cannot carry — `:positional` is one policy for
    /// every child, so it types each argument and cannot say "one
    /// landmark, then at most one offset": `(start)`, `(start -1b)`,
    /// `(start a b)`, `(end x 1b 2b)`, `(start 8b close)`. And the two
    /// PLACES: a relation form as a document ROOT (it is a value, and is
    /// refused rather than passed through as a pacer root), and a
    /// relation on a clip, a note or a keyframe inside a PHRASE's lane,
    /// whose positions are local to phrase zero. An ERR at the relation's
    /// own span; the slot it positioned is not placed.
    relation_invalid,

    /// Relations that wait on one another in a circle, so none can be
    /// first: two cues each at the other, a section that closes where
    /// another opens while that one opens where this one closes. One ERR
    /// per relation ON the cycle, each at its own relation span, every
    /// message naming the whole path (`x.end → y.start → x.end`). A
    /// relation that merely HANGS OFF an unresolved landmark gets
    /// `reference_unresolved` instead. Never a recursion: the resolver is
    /// a bounded work-list, and what is left when it stops is the cycle.
    reference_cycle,

    /// A relation whose landmark exists but never settled: it is on a
    /// `reference_cycle`, or its own position was refused (`position_negative`,
    /// `tick_overflow`, a malformed relation). One ERR per relation, at
    /// its own span, naming the landmark it waited on. A landmark no form
    /// declares at all is NOT this — that is SJON's `not_cross_ref`, and
    /// tempura says nothing beside it.
    reference_unresolved,

    /// A relation inside a formula lane's `:expr` names a landmark no form
    /// declares. SJON does not resolve cross-references inside a
    /// walk-opaque expression — it never looks there — so the loader says
    /// it, at the relation's target token: "names chorus, which no
    /// section declares" (or "which no cue declares"). An ERR, and the
    /// origin it was part of is dropped; the expression keeps its text.
    reference_dangling,

    /// A `(since …)` or `(progress …)` form inside a formula lane's
    /// `:expr` that is not one: `since` takes exactly one relation, and
    /// `progress` exactly two and one `:outside clamp` / `:outside
    /// extend`. Said at the form. An ERR; the origin is dropped.
    origin_invalid,

    /// A `progress` window that does not strictly open before it closes:
    /// its two landings are the same tick or the second is earlier, either
    /// at load or after both ends were quantized onto pacer's lattice. An
    /// ERR at the `(progress …)` form; the lane is not emitted because the
    /// division by a non-positive span has no meaning.
    origin_span,

    /// A formula lane's origin has no EXACT lowering in this score:
    /// positions ride pacer's seconds fallback (where `beat` is not a
    /// musical beat), or the meter's beat changes length where pacer keeps
    /// one. An ERR at the origin's own form; the lane is not emitted, so
    /// the score never carries an unlowered `(since …)`.
    origin_unsupported,

    /// A lane's children disagree with its `:kind`: an `events` lane holds
    /// only `(event …)` children, and no other kind holds one. An ERR at
    /// the first offending child — the manifest types children one at a
    /// time and cannot say which a kind admits, so this is a host check
    /// (Tide slice 3).
    lane_children_mixed,

    /// An `events` lane at the timeline's ROOT. It writes through the
    /// target a `(place …)` binds it to, so it belongs inside a phrase.
    /// An ERR at the lane, which is still read and kept (Tide slice 3).
    events_lane_unplaced,

    /// A `(place …)` bind names a lane the phrase does not declare. An ERR
    /// at the bind (Tide slice 3).
    bind_lane_missing,

    /// A phrase lane no bind in this placement names, or the same lane
    /// bound to the same target twice: every lane of a placed phrase is
    /// bound, and to any one target only once (one lane may drive several
    /// DIFFERENT targets — the packet and the age of one schedule). An ERR
    /// at the bind (the second one, for a repeat), and at the placement for
    /// a lane nothing binds (Tide slice 3).
    bind_lane_count,

    /// A bind names a `query` or `formula` phrase lane: computed, never
    /// placed. An ERR at the bind (Tide slice 3).
    bind_lane_kind,

    /// An events lane's bind without `:output` or without `:idle`;
    /// `:output` or `:idle` on a bind of any other kind; or an `age` idle
    /// that is not one number. An ERR at the bind, or at the value that is
    /// wrong (Tide slice 3).
    bind_output_invalid,

    /// A bind's target arity disagrees with its idle value: `age` needs a
    /// scalar target, and `packet`'s idle must have the target's declared
    /// arity — or exactly four when the document declares no target. An
    /// ERR at the `:idle` value (Tide slice 3).
    bind_arity_mismatch,

    /// `:output age` when the mirrored pacer manifest does not advertise
    /// it. Which outputs exist is a property of the pacer runtime the
    /// manifest mirrors, never a list this build hardcodes. An ERR at the
    /// `:output` value (Tide slice 3).
    event_output_unsupported,

    /// Two writes that would fight over one target: two curve binds on one
    /// target from any placements, or a second trigger writer on a target
    /// that already has one — an events bind, a notes bind or a notes
    /// lane's trigger. An ERR at the later bind, naming the first; legacy
    /// native writers stay legal (Tide slice 3).
    place_writer_conflict,

    /// An events lane whose `(place …)` leaves no onset that survives
    /// quantization: pacer refuses an empty `:at` list, so only the idle
    /// track is emitted. A WARNING at the bind (Tide slice 3).
    event_schedule_empty,

    /// Two events of one placement landing on one pacer tick after
    /// quantization: pacer fires one event there, so the merge is said
    /// once for the lane, with the count and the first merged tick. A
    /// WARNING at the bind; every source stays in the position map (Tide
    /// slice 3).
    event_collision,

    /// A `retarget` whose `"to"` names no landmark of the relation's
    /// KIND: no section is named `intake` for a `(start …)` or an
    /// `(end …)`, no cue has that `:id` for an `(at-cue …)`. An ERR at
    /// the landmark token of the first relation the retarget would have
    /// rewritten; nothing is planned, and the document keeps the landmark
    /// it names. The edit engine's own code for the fact the loader
    /// spells `reference_dangling` (inside a formula lane's `:expr`) and
    /// SJON `not_cross_ref` (everywhere else) — said here before the
    /// write that would earn either (Tide slice 2b).
    edit_reference_dangling,

    /// A `remove` of a section or a cue that relations the plan LEAVES
    /// would still name: the landmark would be deleted out from under
    /// them. An ERR at the landmark's own form, with the count and the
    /// first of them, each as it is spelled and the form that holds it;
    /// nothing is planned. A reference whose own form goes in the same
    /// plan does not count. The edit engine's code for the fact the reload
    /// would spell `reference_dangling` and SJON `not_cross_ref` — said
    /// before the write that would earn either (Tide slice 2b).
    edit_reference_in_use,

    /// A `rename` onto a name another form already holds, where the
    /// loader makes the name unique: a section's `:name` or a cue's `:id`
    /// (each a landmark every relation of its edge resolves to), a lane's
    /// `:name` — among the timeline's lanes, or among one phrase's — a
    /// phrase's `:name`, an anchor's `:id`, or a pass-through scene's name
    /// a section exports under. An ERR at the form that holds the taken
    /// name; nothing is planned (Tide slice 2b).
    edit_name_taken,

    /// A `reorder` moves a root as its VALUE, which carries no comments: a
    /// comment inside the moved form, or in the run that leads it, is not
    /// carried along. A WARNING at the moved root; the move goes through
    /// (Tide slice 2b).
    edit_trivia_lost,

    /// Something planned against one revision of a document was committed
    /// against another: an action list handed back with the revision it was
    /// made at, an edit asked of a document that is not at the revision the
    /// caller expected, or an undo of a transaction the document has moved
    /// past. An ERR naming both revisions — "this plan was made against
    /// revision X and the document is at revision Y; plan again" — and
    /// nothing is written. "A path plus a root is an address, and an address
    /// is where a node is, not which node it is" (SJON §11.2) is the hazard:
    /// committed blind, the plan lands on whatever its addresses now name
    /// (Tide slice 2b).
    plan_stale,

    /// A `(clip …)`'s or a `(place …)`'s repeats would place more items on
    /// one lane than this build derives (`time/derive.zig`'s `MAX_PLACED`).
    /// `:repeat` has no maximum, and the tick grid's ceiling is too far
    /// away to be a bound a host can pay for: four thousand million
    /// repeats of an eight-beat phrase let twenty-four million land there,
    /// which is three gigabytes and an out of memory in the wasm. Said
    /// BEFORE anything is allocated for the lane, at the clip or the
    /// placement, with the count; that lane places nothing, and every
    /// other does (Tide slice 3).
    expansion_limit,
};

/// How much a diagnostic costs its caller. Orthogonal to `Code` — the
/// producer decides, because the same condition is fatal in one verb and
/// an annotation in another.
pub const Severity = enum(u8) {
    /// The value the caller asked for is not usable as asked for.
    err,
    /// The value is usable, and something about it is not what the
    /// document said (a rounding, a promotion, a dropped detail).
    warning,
    /// Nothing is wrong; the producer is reporting a choice it made.
    info,

    /// The severity as a word: `error`, `warning`, `info`. `err` is
    /// `error` because the tag dodges a Zig keyword and nobody reading a
    /// diagnostic line, a JSON envelope or a corpus golden is reading Zig.
    /// The ONE spelling: every renderer asks here rather than keep a
    /// switch of its own. Static text.
    pub fn word(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .info => "info",
        };
    }
};

/// A half-open byte range `[start, end)` into whatever the producer
/// parsed — a document's text or a file's bytes. There is one span type
/// because a diagnostic never crosses from one into the other: the
/// producer that raised it knows which it read, and says so in the
/// message.
pub const Span = struct {
    start: u32,
    end: u32,
};

/// One reported condition.
pub const Diagnostic = struct {
    code: Code,
    severity: Severity,
    span: Span,
    /// Owned by the `List` that formatted it, and valid until that list's
    /// `deinit`. Never borrowed from the caller's buffers.
    message: []const u8,
};

/// This module's error set. Collecting a diagnostic can only fail the way
/// any allocation fails — a defective document is never an error here, it
/// IS the diagnostic (the SJON discipline, `CLAUDE.md`).
pub const Error = error{OutOfMemory};

/// The collector every producer fills: arena-backed, so a caller frees a
/// whole report in one call and no message outlives its list.
///
/// `init(gpa)` / `defer deinit()` is the whole lifetime (the memory model
/// in `src/root.zig`'s header). The list never retains the caller's GPA
/// beyond the arena it hands it to, and entries keep INSERTION order —
/// the order a producer walked its input is the order a host prints.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Diagnostic) = .empty,

    /// An empty list whose arena draws on `gpa`. Allocates nothing until
    /// the first `add`.
    pub fn init(gpa: std.mem.Allocator) List {
        return .{ .arena = .init(gpa) };
    }

    /// Free every entry and every message at once. Any `items()` slice
    /// and any message taken from the list dies here.
    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }

    /// Append one diagnostic, formatting its message into the arena.
    ///
    /// The only failure is `OutOfMemory`: a diagnostic is never itself a
    /// reportable condition.
    pub fn add(
        self: *List,
        code: Code,
        severity: Severity,
        span: Span,
        comptime fmt: []const u8,
        args: anytype,
    ) Error!void {
        // The write side of `invariantsOf`'s span clause: a producer that
        // hands in an inverted span has a bug, whatever the input was.
        std.debug.assert(span.start <= span.end);
        const arena = self.arena.allocator();
        const message = try std.fmt.allocPrint(arena, fmt, args);
        try self.entries.append(arena, .{
            .code = code,
            .severity = severity,
            .span = span,
            .message = message,
        });
    }

    /// Append every entry of `from` in order, copying each message into
    /// this list's arena: how a producer folds a sub-producer's report
    /// into its own. `from` is borrowed; its list may be freed afterwards.
    pub fn extend(self: *List, from: []const Diagnostic) Error!void {
        for (from) |d| try self.add(d.code, d.severity, d.span, "{s}", .{d.message});
    }

    /// `extend`, with every span moved `base` bytes on: a sub-producer
    /// that spanned a slice of the input (a pattern's packed bytes, a
    /// chunk's body) reports in the whole input's coordinates. Saturates,
    /// so a span never wraps past the u32 range it lives in.
    pub fn extendAt(self: *List, from: []const Diagnostic, base: u32) Error!void {
        for (from) |d| {
            const span: Span = .{ .start = d.span.start +| base, .end = d.span.end +| base };
            try self.add(d.code, d.severity, span, "{s}", .{d.message});
        }
    }

    /// The report so far, in insertion order. Borrowed from the list.
    pub fn items(self: *const List) []const Diagnostic {
        return self.entries.items;
    }

    /// The read side: what every consumer of a WHOLE list may assume of
    /// it, asserted once at its entry (plan 12). `invariantsOf` is the
    /// same check over a borrowed slice, for a consumer that was handed
    /// several lists' entries joined.
    pub fn invariants(self: *const List) void {
        invariantsOf(self.entries.items);
    }

    /// Whether any entry is an `err` — the one question a caller asks
    /// before using the value a producer returned alongside the list.
    pub fn hasErrors(self: *const List) bool {
        for (self.entries.items) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }

    /// How many entries carry `code`, at any severity. The corpus and the
    /// tests count by code; nothing in the library branches on it.
    pub fn count(self: *const List, code: Code) usize {
        var n: usize = 0;
        for (self.entries.items) |d| {
            if (d.code == code) n += 1;
        }
        return n;
    }
};

/// What a consumer may assume of any run of diagnostics, wherever they
/// came from: every span runs forward (`start <= end`, asserted at the
/// write side in `add` too), and every code's ordinal is one `code_order`
/// pins, so what goes on the wire as a `u16` is a code a decoder with this
/// enum can name. Free in `ReleaseSmall`, where a violated assertion is
/// undefined behaviour rather than a trap: no producer may hand one in.
///
/// The span clause holds because the readers clamp: the IT reader spans a
/// truncation from a DECLARED offset, which may lie past the file's end,
/// and `itf/read.zig`'s `toEnd` clamps it to the length.
pub fn invariantsOf(diags: []const Diagnostic) void {
    for (diags) |d| {
        std.debug.assert(d.span.start <= d.span.end);
        const ordinal = @intFromEnum(d.code);
        std.debug.assert(ordinal < code_order.len);
        std.debug.assert(code_order[ordinal] == d.code);
    }
}

/// Every variant in ordinal order, pinned by NAME — the table the test
/// below walks. Append here in the same edit that appends to `Code`.
///
/// Deliberately a container-level const and NOT a literal inside a test
/// body: `tools/audit_diagnostic_coverage.sh` reads test bodies to find
/// out which codes a test names, and a table of all of them inside one
/// would hand every code its coverage for free — the audit would never
/// be able to fail again.
const code_order = [_]Code{
    .unit_required,
    .position_not_integer,
    .position_negative,
    .tick_overflow,
    .tempo_map_invalid,
    .meter_map_invalid,
    .meter_off_bar,
    .conductor_conflict,
    .timeline_duplicate,
    .anchor_missing,
    .anchor_dump_duplicate,
    .anchor_conflict,
    .anchor_mismatch,
    .anchor_unavailable,
    .address_invalid,
    .bound_lane_has_content,
    .bound_kind_invalid,
    .note_overlap,
    .clip_lane_missing,
    .clip_nested,
    .phrase_lane_bound,
    .passthrough_conducts,
    .scene_duplicate,
    .passthrough_preferred_native,
    .it_field_not_materialized,
    .division_inexact,
    .smpte_tempo_ignored,
    .smf_format2,
    .smf_bad_header,
    .smf_ntrks_mismatch,
    .smf_chunk_truncated,
    .smf_track_truncated,
    .smf_unknown_chunk,
    .smf_riff_unwrapped,
    .smf_running_status_across_meta,
    .smf_set_tempo_zero,
    .vlq_too_long,
    .at_not_monotone,
    .end_of_track_missing,
    .end_of_track_early,
    .ppq_rescale_inexact,
    .note_retrigger,
    .ease_hint_mismatch,
    .it_bad_magic,
    .it_truncated,
    .it_count_exceeds_spec,
    .it_history_flag_without_block,
    .it_pattern_rows_out_of_range,
    .it_command_unknown,
    .it_pattern_too_large,
    .it_sample_extent_truncated,
    .it_parapointer_out_of_range,
    .it_message_encoding_lossy,
    .it_no_instrument,
    .walk_runaway,
    .residue_only,
    .residue_stale,
    .residue_version,
    .residue_newer_kept,
    .residue_corrupt,
    .residue_partial,
    .residue_tail_truncated,
    .edit_target_bound,
    .edit_would_duplicate,
    .edit_overlap,
    .edit_off_bar,
    .edit_pattern_shared,
    .edit_range_empty,
    .edit_inexact,
    .edit_readonly_passthrough,
    .export_bpm_out_of_range,
    .export_meter_unsupported,
    .render_inexact,
    .render_cc_missing,
    .render_format_promoted,
    .render_channels_exhausted,
    .render_polyphony_exceeded,
    .tempo_inexact,
    .build_cross_kind,
    .smf_status_invalid,
    .sjon_diagnostic,
    .timeline_missing,
    .note_key_invalid,
    .lane_duplicate,
    .residue_unencodable,
    .export_onset_budget,
    .export_key_budget,
    .export_tempo_budget,
    .it_midi_macro_invalid,
    .export_zero_length,
    .frame_inexact,
    .frame_rate_missing,
    .bounds_reversed,
    .offset_unsupported,
    .relation_invalid,
    .reference_cycle,
    .reference_unresolved,
    .reference_dangling,
    .origin_invalid,
    .origin_span,
    .origin_unsupported,
    .lane_children_mixed,
    .events_lane_unplaced,
    .bind_lane_missing,
    .bind_lane_count,
    .bind_lane_kind,
    .bind_output_invalid,
    .bind_arity_mismatch,
    .event_output_unsupported,
    .place_writer_conflict,
    .event_schedule_empty,
    .event_collision,
    .edit_reference_dangling,
    .edit_reference_in_use,
    .edit_name_taken,
    .edit_trivia_lost,
    .plan_stale,
    .expansion_limit,
};

test "Diag.Code: ordinals are dense and unique — the wire contract" {
    const fields = @typeInfo(Code).@"enum".fields;
    try testing.expect(fields.len > 0);

    // Dense: variant i has ordinal i. Nobody may pin an explicit value,
    // because a hole would make the ordinal space unreadable to a decoder
    // that only has an older enum.
    inline for (fields, 0..) |f, i| {
        try testing.expectEqual(i, f.value);
    }

    // Unique follows: distinct indices with `value == index` cannot
    // collide, so density IS ordinal uniqueness. (A repeated NAME is a
    // compile error in Zig, so there is nothing for a test to add there.)

    // The last variant carries the count − 1, so appending is the only
    // edit that keeps this true.
    const last: Code = @enumFromInt(fields.len - 1);
    try testing.expectEqual(fields.len - 1, @intFromEnum(last));
}

test "Diag.Code: every code is pinned by name to its ordinal" {
    // The append-only surface, spelled out: a code's ORDINAL is what
    // crosses the wire (`'TPDG'`), so a reorder, a removal or a rename is
    // a breaking change and has to fail here. The table it walks is
    // `code_order`, a container-level const — see the note there for why
    // it may not move into this body.
    try testing.expectEqual(@typeInfo(Code).@"enum".fields.len, code_order.len);
    for (code_order, 0..) |code, i| {
        try testing.expectEqual(i, @intFromEnum(code));
    }
}

test "Diag.Code: the frame pair appends after export_zero_length, 90 then 91" {
    // T2's two codes, appended at the END as the wire contract demands —
    // `frame_inexact` the warning of a frame that lands between ticks,
    // `frame_rate_missing` the error of an `f` position with no declared
    // rate — and the severities their producers choose, spelled the one
    // way every renderer prints.
    try testing.expectEqual(@as(u16, 89), @intFromEnum(Code.export_zero_length));
    try testing.expectEqual(@as(u16, 90), @intFromEnum(Code.frame_inexact));
    try testing.expectEqual(@as(u16, 91), @intFromEnum(Code.frame_rate_missing));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .frame_inexact,
        .warning,
        .{ .start = 4, .end = 8 },
        "frame 1 lands between ticks at :fps [30000 1001]",
        .{},
    );
    try list.add(
        .frame_rate_missing,
        .err,
        .{ .start = 12, .end = 16 },
        "this document declares no :fps",
        .{},
    );
    const got = list.items();
    try testing.expectEqual(Code.frame_inexact, got[0].code);
    try testing.expectEqual(Severity.warning, got[0].severity);
    try testing.expectEqual(Code.frame_rate_missing, got[1].code);
    try testing.expectEqual(Severity.err, got[1].severity);
    list.invariants();
}

test "Diag.Code: the relation five append after frame_rate_missing, 92 through 96" {
    // Tide slice 1's five codes, appended at the END in the order the
    // resolver meets them: the three a relation's own numbers earn
    // (`bounds_reversed`, `offset_unsupported`, `relation_invalid`) and
    // the two a set of relations earns together (`reference_cycle`,
    // `reference_unresolved`). The ordinals are the wire: an older decoder
    // reads the ninety-two it knows and stops.
    try testing.expectEqual(@as(u16, 91), @intFromEnum(Code.frame_rate_missing));
    try testing.expectEqual(@as(u16, 92), @intFromEnum(Code.bounds_reversed));
    try testing.expectEqual(@as(u16, 93), @intFromEnum(Code.offset_unsupported));
    try testing.expectEqual(@as(u16, 94), @intFromEnum(Code.relation_invalid));
    try testing.expectEqual(@as(u16, 95), @intFromEnum(Code.reference_cycle));
    try testing.expectEqual(@as(u16, 96), @intFromEnum(Code.reference_unresolved));
}

test "Diag.Code: the origin four append after reference_unresolved, 97 through 100" {
    // Tide slice 2's codes, appended at the END in the order a formula
    // lane's origins are read, lowered and refused: the dangling name SJON
    // cannot see inside a walk-opaque expression, the two shapes a load
    // refuses, and the export-time refusal of a score with no exact
    // lowering. The ordinals are the wire: an older decoder reads the
    // ninety-seven it knows and stops.
    try testing.expectEqual(@as(u16, 96), @intFromEnum(Code.reference_unresolved));
    try testing.expectEqual(@as(u16, 97), @intFromEnum(Code.reference_dangling));
    try testing.expectEqual(@as(u16, 98), @intFromEnum(Code.origin_invalid));
    try testing.expectEqual(@as(u16, 99), @intFromEnum(Code.origin_span));
    try testing.expectEqual(@as(u16, 100), @intFromEnum(Code.origin_unsupported));
}

test "Diag.Code: the placement nine append after origin_unsupported, 101 through 109" {
    // Tide slice 3's codes, appended at the END: the two a lane's children
    // and home earn (`lane_children_mixed`, `events_lane_unplaced`), then
    // the seven a placement's binds earn. The ordinals are the wire: an
    // older decoder reads the hundred-and-one it knows and stops.
    try testing.expectEqual(@as(u16, 100), @intFromEnum(Code.origin_unsupported));
    try testing.expectEqual(@as(u16, 101), @intFromEnum(Code.lane_children_mixed));
    try testing.expectEqual(@as(u16, 102), @intFromEnum(Code.events_lane_unplaced));
    try testing.expectEqual(@as(u16, 103), @intFromEnum(Code.bind_lane_missing));
    try testing.expectEqual(@as(u16, 104), @intFromEnum(Code.bind_lane_count));
    try testing.expectEqual(@as(u16, 105), @intFromEnum(Code.bind_lane_kind));
    try testing.expectEqual(@as(u16, 106), @intFromEnum(Code.bind_output_invalid));
    try testing.expectEqual(@as(u16, 107), @intFromEnum(Code.bind_arity_mismatch));
    try testing.expectEqual(@as(u16, 108), @intFromEnum(Code.event_output_unsupported));
    try testing.expectEqual(@as(u16, 109), @intFromEnum(Code.place_writer_conflict));
}

test "Diag.Code: the event two append after place_writer_conflict, 110 then 111" {
    // The two codes an exported events lane raises: an empty schedule
    // (warning, only the idle writer goes out) and a quantization
    // collision (warning, one event fires where two arrived). Appended at
    // the END, so an older decoder reads the hundred and ten it knows and
    // stops.
    try testing.expectEqual(@as(u16, 109), @intFromEnum(Code.place_writer_conflict));
    try testing.expectEqual(@as(u16, 110), @intFromEnum(Code.event_schedule_empty));
    try testing.expectEqual(@as(u16, 111), @intFromEnum(Code.event_collision));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .event_schedule_empty,
        .warning,
        .{ .start = 4, .end = 9 },
        "only the idle writer is emitted",
        .{},
    );
    try list.add(
        .event_collision,
        .warning,
        .{ .start = 12, .end = 20 },
        "two events fire as one at {s}",
        .{"23b"},
    );
    const got = list.items();
    try testing.expectEqual(Code.event_schedule_empty, got[0].code);
    try testing.expectEqual(Severity.warning, got[0].severity);
    try testing.expectEqual(Code.event_collision, got[1].code);
    try testing.expectEqual(Severity.warning, got[1].severity);
    list.invariants();
}

test "Diag.Code: edit_reference_dangling appends after event_collision, 112" {
    // Tide slice 2b's one code: a `retarget` whose landmark is not there,
    // refused before a write. Appended at the END, so an older decoder
    // reads the hundred and eleven it knows and stops.
    try testing.expectEqual(@as(u16, 111), @intFromEnum(Code.event_collision));
    try testing.expectEqual(@as(u16, 112), @intFromEnum(Code.edit_reference_dangling));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .edit_reference_dangling,
        .err,
        .{ .start = 4, .end = 9 },
        "no section is named {s}",
        .{"intake"},
    );
    const got = list.items();
    try testing.expectEqual(Code.edit_reference_dangling, got[0].code);
    try testing.expectEqual(Severity.err, got[0].severity);
    try testing.expectEqualStrings("no section is named intake", got[0].message);
    list.invariants();
}

test "Diag.Code: the edit three append after edit_reference_dangling, 113 through 115" {
    // Tide slice 2b's last three edit codes, appended at the END in the
    // order the operations meet them: a removal that would strand a
    // reference, a rename onto a taken name, and a move that loses a
    // comment. The ordinals are the wire: an older decoder reads the
    // hundred and twelve it knows and stops.
    try testing.expectEqual(@as(u16, 112), @intFromEnum(Code.edit_reference_dangling));
    try testing.expectEqual(@as(u16, 113), @intFromEnum(Code.edit_reference_in_use));
    try testing.expectEqual(@as(u16, 114), @intFromEnum(Code.edit_name_taken));
    try testing.expectEqual(@as(u16, 115), @intFromEnum(Code.edit_trivia_lost));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .edit_trivia_lost,
        .warning,
        .{ .start = 4, .end = 9 },
        "a comment in {s} is not carried along",
        .{"(section …)"},
    );
    const got = list.items();
    try testing.expectEqual(Code.edit_trivia_lost, got[0].code);
    try testing.expectEqual(Severity.warning, got[0].severity);
    list.invariants();
}

test "Diag.Code: plan_stale appends after edit_trivia_lost, 116" {
    // The one code the revision-checked transaction and its undo raise: a
    // plan, an expectation or a record that no longer names the document in
    // hand. Appended at the END, so an older decoder reads the hundred and
    // fifteen it knows and stops.
    try testing.expectEqual(@as(u16, 115), @intFromEnum(Code.edit_trivia_lost));
    try testing.expectEqual(@as(u16, 116), @intFromEnum(Code.plan_stale));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .plan_stale,
        .err,
        .{ .start = 0, .end = 0 },
        "this plan was made against revision {s} and the document is at revision {s}; plan again",
        .{ "aaaa", "bbbb" },
    );
    const got = list.items();
    try testing.expectEqual(Code.plan_stale, got[0].code);
    try testing.expectEqual(Severity.err, got[0].severity);
    try testing.expectEqualStrings(
        "this plan was made against revision aaaa and the document is at revision bbbb; plan again",
        got[0].message,
    );
    list.invariants();
}

test "Diag.Code: expansion_limit appends after plan_stale, 117" {
    // The one code the repeat expansion raises when a clip or a placement
    // would derive more than this build places on one lane. Appended at the
    // END, so an older decoder reads the hundred and sixteen it knows and
    // stops.
    try testing.expectEqual(@as(u16, 116), @intFromEnum(Code.plan_stale));
    try testing.expectEqual(@as(u16, 117), @intFromEnum(Code.expansion_limit));

    var list: List = .init(testing.allocator);
    defer list.deinit();
    try list.add(
        .expansion_limit,
        .err,
        .{ .start = 0, .end = 0 },
        "this {s}'s repeats would place {d} items on one lane, past the {d} this build derives",
        .{ "clip", @as(i64, 24_409_183), @as(usize, 1 << 20) },
    );
    const got = list.items();
    try testing.expectEqual(Code.expansion_limit, got[0].code);
    try testing.expectEqual(Severity.err, got[0].severity);
    try testing.expectEqualStrings(
        "this clip's repeats would place 24409183 items on one lane, past the 1048576 " ++
            "this build derives",
        got[0].message,
    );
    list.invariants();
}

test "Diag.List: add formats the message and preserves insertion order" {
    var list: List = .init(testing.allocator);
    defer list.deinit();

    try testing.expectEqual(@as(usize, 0), list.items().len);

    try list.add(
        .tick_overflow,
        .err,
        .{ .start = 4, .end = 9 },
        "tick {d} is past the grid ceiling",
        .{@as(i64, 1) << 53},
    );
    try list.add(
        .note_overlap,
        .warning,
        .{ .start = 12, .end = 20 },
        "lane {s} overlaps at {d}",
        .{ "kick", 3 },
    );

    const got = list.items();
    try testing.expectEqual(@as(usize, 2), got.len);

    try testing.expectEqual(Code.tick_overflow, got[0].code);
    try testing.expectEqual(Severity.err, got[0].severity);
    try testing.expectEqual(Span{ .start = 4, .end = 9 }, got[0].span);
    try testing.expectEqualStrings(
        "tick 9007199254740992 is past the grid ceiling",
        got[0].message,
    );

    try testing.expectEqual(Code.note_overlap, got[1].code);
    try testing.expectEqual(Severity.warning, got[1].severity);
    try testing.expectEqual(Span{ .start = 12, .end = 20 }, got[1].span);
    try testing.expectEqualStrings("lane kick overlaps at 3", got[1].message);
}

test "Diag.List: the message belongs to the list's arena, not the caller's buffer" {
    // The ownership contract: a producer formats from whatever it has on
    // hand — a slice into the document, a stack buffer — and the list
    // outlives all of it.
    var list: List = .init(testing.allocator);
    defer list.deinit();

    var lane = [_]u8{ 'k', 'i', 'c', 'k' };
    try list.add(
        .clip_lane_missing,
        .err,
        .{ .start = 0, .end = 1 },
        "lane {s} is missing",
        .{lane[0..]},
    );
    @memset(&lane, 'x');

    try testing.expectEqualStrings("lane kick is missing", list.items()[0].message);
}

test "Diag.List: invariants hold on an empty list, a full one and a joined slice" {
    var list: List = .init(testing.allocator);
    defer list.deinit();
    list.invariants();

    // Only codes this file's other tests already name: a test body here
    // counts as coverage for `tools/zt audit-diagnostics`, and a new name
    // would hand a code coverage nobody earned.
    try list.add(.tick_overflow, .err, .{ .start = 0, .end = 0 }, "empty span", .{});
    try list.add(.build_cross_kind, .info, .{ .start = 3, .end = 9 }, "another", .{});
    list.invariants();

    // A consumer handed several lists joined checks the slice it got.
    var joined: std.ArrayList(Diagnostic) = .empty;
    defer joined.deinit(testing.allocator);
    try joined.appendSlice(testing.allocator, list.items());
    try joined.appendSlice(testing.allocator, list.items());
    invariantsOf(joined.items);
    try testing.expectEqual(@as(usize, 4), joined.items.len);
}

test "Diag.List: extend copies another list's report, in order, into its own arena" {
    const gpa = std.testing.allocator;
    var into = List.init(gpa);
    defer into.deinit();
    try into.add(.tick_overflow, .err, .{ .start = 0, .end = 1 }, "first", .{});
    {
        var from = List.init(gpa);
        defer from.deinit();
        try from.add(.tick_overflow, .warning, .{ .start = 2, .end = 3 }, "second", .{});
        try from.add(.tick_overflow, .info, .{ .start = 4, .end = 5 }, "third", .{});
        try into.extend(from.items());
        try into.extendAt(from.items()[0..1], 10);
    }
    // `from` is gone; the copies are the list's own.
    const got = into.items();
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("second", got[1].message);
    try std.testing.expectEqual(Severity.info, got[2].severity);
    try std.testing.expectEqual(@as(u32, 12), got[3].span.start);
    try std.testing.expectEqual(@as(u32, 13), got[3].span.end);
    into.invariants();
}

test "Diag.List: hasErrors reflects severity and count is per code" {
    var list: List = .init(testing.allocator);
    defer list.deinit();

    try testing.expect(!list.hasErrors());
    try testing.expectEqual(@as(usize, 0), list.count(.render_inexact));

    // A warning and an info are not errors: a dump annotated with either
    // is still a dump the caller may keep.
    try list.add(.render_inexact, .warning, .{ .start = 0, .end = 2 }, "rounded to the grid", .{});
    try list.add(.render_inexact, .info, .{ .start = 2, .end = 4 }, "rounded again", .{});
    try testing.expect(!list.hasErrors());
    try testing.expectEqual(@as(usize, 2), list.count(.render_inexact));

    try list.add(
        .build_cross_kind,
        .err,
        .{ .start = 9, .end = 11 },
        "a .mid document cannot build a .it file",
        .{},
    );
    try testing.expect(list.hasErrors());
    try testing.expectEqual(@as(usize, 1), list.count(.build_cross_kind));
    try testing.expectEqual(@as(usize, 2), list.count(.render_inexact));
    try testing.expectEqual(@as(usize, 0), list.count(.tick_overflow));
}

test "Diag.Severity.word: the three words every renderer prints" {
    // The CLI's lines and JSON and the corpus goldens all spell these, so
    // a change here moves every one of them at once — deliberately.
    try testing.expectEqualStrings("error", Severity.err.word());
    try testing.expectEqualStrings("warning", Severity.warning.word());
    try testing.expectEqualStrings("info", Severity.info.word());
}
