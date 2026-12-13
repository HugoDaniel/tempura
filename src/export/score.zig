//! `exportScore` — the one door from tempura to pacer (plan 08, "What is
//! emitted").
//!
//! A `Doc` and its `Derived` in, a pacer score a person then edits out,
//! in exactly the order plan 08 prints it:
//!
//! ```
//! ; exported from impulsos.sjon (conductor: impulse-04.it, 12 lanes, 4 sections) by tempura 0.2.0
//! ; positions: 3 rounded (max 0.0000027b); onsets: 2 aggregated
//! ; warning: meter changes to [3 4] at bar 32; pacer keeps [4 4] …
//! (transport :bpm 125 :meter [4 4] :dur 128bar :end loop)
//! (tempo :at 64bar :bpm 150)
//! ; cue "bar 41" — bar 40
//! (scene :name intro :at 0bar :dur 16bar)
//! (trigger :target kick :at [0bar 1b 2b 3b])
//! (track :target glow (key …) …)
//! (track :target hats :pattern (euclid 3 8 1))
//! (track :target pulse :expr (sin (* beat 6.2832)))
//! (control …)   ; every pacer root, verbatim, comments included
//! ```
//!
//! **A cue is a comment.** pacer has no form for a point, so each cue is
//! a comment naming the bar it sits in — and, when the cue carries an
//! `:id`, the id first: that is the landmark an `(at-cue …)` relation
//! lands on, and the comment is where a reader of the score meets it.
//!
//! **One meter, one transport.** pacer's `(transport …)` carries a
//! single `:meter`, so the score takes the document's FIRST one. A meter
//! pacer cannot spell at all (a component past `meter-component`'s 1..16,
//! or a denominator with no exact bar) and a meter that CHANGES are the
//! same warning, `export_meter_unsupported`: positions stay exact —
//! under the `[4 4]` fallback a pacer beat is a quarter — and only the
//! bar and phase lanes drift. `:bpm` is `qpm · d / 4`, because pacer's
//! beat is a `4 / d` note and tempura's tempo is per quarter; pacer's
//! `bpm-value` 1..1000 is checked before anything is emitted
//! (`export_bpm_out_of_range`, an error).
//!
//! **The 512 fallback.** pacer holds `MAX_TEMPO_SEGMENTS = 512` tempo
//! segments. Adjacent equal tempi coalesce always; past the cap,
//! segments within `--tempo-eps` coalesce too; and if even that is not
//! enough — a per-tick `T0x` slide over a song — the table is dropped
//! and every position prints in SECONDS off the real tempo map, with
//! `export_tempo_budget`. The piece still sounds right; its beat lanes
//! run on the transport's one tempo.
//!
//! **Lanes in document order.** Plan 08 lists the emissions by KIND;
//! this prints them in the order the document wrote its lanes, which is
//! the same list for the plan's own example and keeps a person's score
//! looking like their document. A `notes` lane is a `(trigger …)`, a
//! `curve` lane a `(track …)` with keys, a `query` lane a `:pattern` and
//! a `formula` lane an `:expr`, the last two verbatim — tempura carries
//! those two vocabularies, it does not re-spell them.
//!
//! **Pass-through, minus what would collide.** Every pacer root is
//! printed after tempura's own emissions, verbatim, with the comments
//! that rode above it. The two exceptions are the two that would make
//! the emitted text REFUSE to load: a `(transport …)` or `(tempo …)`
//! (`passthrough_conducts`) and a `(scene …)` under a section's name
//! (`scene_duplicate`). Both are errors, and skipping the root keeps the
//! text loadable so a person can see the rest of their score while they
//! fix the collision.

const std = @import("std");
const testing = std.testing;

const Diag = @import("../Diag.zig");
const Schema = @import("../Schema.zig");
const checks = @import("../doc/checks.zig");
const doc = @import("../doc/doc.zig");
const time = @import("../time/time.zig");

const lanes = @import("lanes.zig");
const origins = @import("origins.zig");
const pos = @import("pos.zig");
const simplify = @import("simplify.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Grid = time.Grid;
const TimeMap = time.TimeMap;
const derive = time.derive;

/// Exporting can only fail the way any allocation fails. Every defect of
/// a DOCUMENT is a diagnostic on the returned result.
pub const Error = error{OutOfMemory};

/// "These steps were a named curve between these two ticks" — re-exported
/// so a caller needs one import.
pub const EaseHint = lanes.EaseHint;

/// pacer's per-score tempo cap (`pacer/src/TrackTable.zig`).
pub const MAX_TEMPO_SEGMENTS: usize = 512;

/// pacer's parked `:at`-list cap (plan 08, "The key budget", item 4).
pub const MAX_ONSETS: usize = 1000;

/// The exporter's switches — the CLI's flags, one struct.
pub const Options = struct {
    /// Emit a sibling `(track :target <name>-vel …)` of `vel / 127` for
    /// every notes lane.
    velocity: bool = false,
    /// Print a bound curve lane's steps as `linear` ramps rather than
    /// `hold` stairs — "the ramp the DAW's automation sampled, a better
    /// signal than the file carries" (plan 08). The plan spells this as
    /// the LANE's `:ease linear`; `schema/tempura.sjon`'s `(lane …)` has
    /// no `:ease` key (only a `(keyframe …)` does, and a bound lane has
    /// no keyframes), so the switch lives here, on the exporter, for the
    /// whole document. A per-lane key would be a manifest change, and
    /// the manifest is frozen.
    ease_linear: bool = false,
    /// The simplification tolerance for a bound curve lane. The CC
    /// quantum by default, and the header comment states it.
    eps: f32 = 1.0 / 127.0,
    /// Ignore every easing hint, verified or not.
    no_hints: bool = false,
    /// How close two tempo segments have to be, in pacer bpm, before
    /// they coalesce under the 512 cap.
    tempo_eps: f64 = 0.01,
    /// The per-track share of pacer's `MAX_KEYS`; past it, a warning.
    max_keys_per_track: u32 = 512,
    /// `renderSmf`'s flag (a `marker` per section start), carried here
    /// so the CLI has ONE options struct. `exportScore` never reads it:
    /// a pacer score gets `(scene …)` forms, which is the same
    /// information in pacer's own vocabulary.
    section_markers: bool = false,
    /// What the header comment calls the document.
    source_name: []const u8 = "",
    /// What the header comment calls tempura.
    version: []const u8 = "0.2.0",
};

/// One trigger the score emitted, and the pacer ticks its events land
/// on — what the node landing proof reads back through `pacer.wasm`.
///
/// The exporter is the only thing that knows these: the beat mode gets
/// them off the lattice and the seconds mode off the tempo map, and a
/// test that recomputed them would be checking its own arithmetic.
pub const Landing = struct {
    target: []const u8,
    ticks: []const i64,
};

/// One emitted position, bound to the document node(s) it came from.
///
/// The span END is the exporter's alone: `text` is a byte span into
/// `Result.text`, and `doc` the byte span(s) into the document text, one
/// per document node that fed the position. Several means the exporter's
/// own arithmetic merged sources: aggregation onto one pacer tick, or a
/// tempo run coalesced. A bound curve lane's key is NOT one of those
/// cases: its steps live in the anchor and no `Doc` node stands for one,
/// so every key names the lane, one span however many steps the budget
/// collapsed (`lanes.curve`); a native keyframe keeps its own span and
/// bypasses the budget entirely.
///
/// A consumer turns a `doc` span into the edit engine's address (root
/// index plus path) with SJON's `sjon_address_of_span` over the document
/// text; that end is SJON's and is not spelled here.
pub const MapEntry = struct {
    text: Diag.Span,
    doc: []const Diag.Span,
};

/// What one document span of an emitted position IS — the companion's
/// answer to "why is this span here". `none` is a span the exporter does
/// not label (the transport's points, a pass-through root); it rides only
/// inside a write another contribution already made worth reading.
pub const Role = enum(u8) {
    none,
    tempo,
    meter,
    cue,
    section,
    lane,
    note,
    keyframe,
    clip,
    event,
    /// The `(place …)` form.
    placement,
    /// The `(bind …)` form that decided a placed write's target.
    binding,
    /// A `(<edge> …)` form that positioned the write.
    relation,
    /// The landmark's own token inside that relation.
    landmark_token,
    /// The relation's offset token.
    offset,
    /// The form that DECLARES the landmark (a section's or a cue's).
    landmark,
};

/// One document span a write came from, and what it is.
///
/// `place` names the `(place …)` for a placement, and a legacy clip's
/// index on its lane for a clip's content. A clip's content has no
/// `bind` — and neither does a placement's own form, so "no binding" is
/// not what makes a clip: the roles `placement` and `binding` name a
/// placement, and any other role with no `bind` is the clip's.
/// `child` is the item's index among its own kind on the phrase lane and
/// `repeat` which play of the phrase put it there. `edge` is set on the
/// four relation roles.
pub const Contribution = struct {
    span: Diag.Span,
    role: Role,
    edge: ?time.Relations.Edge = null,
    place: ?u32 = null,
    bind: ?u32 = null,
    child: ?u32 = null,
    repeat: ?u32 = null,
};

/// One map entry's companion: `entry` indexes `Result.map`, so a
/// consumer that walks the map looks its write up by entry. A write is
/// present exactly when it has a labelled contribution; an entry with
/// nothing to add (the transport's points, a pass-through root) has none.
pub const Write = struct {
    entry: u32,
    contributions: []const Contribution,
};

/// One end of a formula lane's origin, resolved: where it landed, the
/// relation it was written as, and the form that declares the landmark.
pub const Landmark = struct {
    tick: i64,
    edge: time.Relations.Edge,
    /// The whole `(<edge> …)` form.
    form: Diag.Span,
    /// The landmark token inside it.
    target: Diag.Span,
    /// The offset token; empty when none was written.
    offset: Diag.Span,
    /// The `(section …)` or `(cue …)` that declares the landmark. Empty
    /// only for a document built by hand with no declaration.
    declaration: Diag.Span,
};

/// One formula lane's origin as it was emitted. One per lowered origin
/// of a lane the export emitted — never one for an origin the export
/// refused or dropped.
pub const OriginRecord = struct {
    /// The lane's index in `Doc.lanes`.
    lane: u32,
    kind: doc.Origin.Kind,
    outside: doc.Origin.Outside,
    from: Landmark,
    until: ?Landmark = null,
};

/// The companion: one write per map entry that has something to say, and
/// one record per emitted origin. Owned by the result's arena.
pub const Origins = struct {
    writes: []const Write = &.{},
    origins: []const OriginRecord = &.{},
};

/// The score, the report, and what the conversion cost.
pub const Result = struct {
    /// The emitted text. Empty when a zero length refuses export. Owned by `arena`.
    text: []u8,
    diags: Diag.List,
    /// How many positions left pacer's lattice, and by how much.
    counter: pos.Counter,
    /// How many onsets merged onto a pacer tick another already held.
    aggregated: u32,
    /// The meter actually emitted — the document's, or `[4 4]`.
    meter: [2]u8,
    /// Whether the 512 fallback fired and every position is in seconds.
    seconds_mode: bool,
    /// Every `(trigger …)` emitted, with the ticks its events claim.
    landings: []const Landing,
    /// Every emitted position, in emission order: the transport's four
    /// points, each scene's `:at` and `:dur`, each tempo form's `:at` and
    /// `:bpm`, each cue comment, each trigger `:at` element (and its
    /// `-vel` key), each `(key …)` position, and each pass-through root's
    /// own bytes. Text coordinates into `text`; document coordinates into
    /// the text the `Doc` was read from.
    map: []const MapEntry,
    /// The versioned companion to `map`: what each contributing span is,
    /// what positioned it, and every origin a formula lane declared.
    /// Built in the same emission, never a second pass; `'TPMP'`'s bytes
    /// do not read it.
    origins: Origins,
    arena: std.heap.ArenaAllocator,

    /// Frees the text, the landings and the report, in one call; the value
    /// is spent.
    pub fn deinit(self: *Result) void {
        self.diags.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// A `Doc` and its `Derived` in, a pacer score out.
///
/// `hints` are the easing hints for this document's bound curve lanes
/// (the SMF bridge's `ease_hint` events today; task 15 wires the residue
/// source). Pass `&.{}` for none.
pub fn exportScore(
    gpa: Allocator,
    d: *const doc.Doc,
    derived: *const derive.Derived,
    hints: []const EaseHint,
    opts: Options,
) Error!Result {
    // Which `:output` members the runtime this score targets advertises:
    // the mirrored pacer manifest, asked here rather than trusted from
    // the load, because the exporter may be handed a `Doc` nobody
    // validated.
    return exportScoreWithOutputs(gpa, d, derived, hints, opts, .{
        .packet = Schema.pacer_trigger_outputs.packet,
        .age = Schema.pacer_trigger_outputs.age,
    });
}

/// `exportScore` with the supported `:output` set handed in. The public
/// door asks the mirrored manifest; a test hands a runtime that does not
/// know `age` and sees the refusal the load would have raised.
pub fn exportScoreWithOutputs(
    gpa: Allocator,
    d: *const doc.Doc,
    derived: *const derive.Derived,
    hints: []const EaseHint,
    opts: Options,
    outputs: checks.EventOutputs,
) Error!Result {
    d.invariants();
    derived.invariants();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    // Everything the emission needs only while it runs — the coalesced
    // tempo table, each curve's keys, the body before the header goes
    // on top of it — lives here and dies with this frame, so the result
    // keeps the text and the landings and nothing else.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    var e: Emitter = .{
        .arena = arena.allocator(),
        .scratch_arena = scratch.allocator(),
        .doc = d,
        .derived = derived,
        .map = &derived.map,
        .opts = opts,
        .diags = &diags,
        .hints = hints,
        .outputs = outputs,
    };

    try e.chooseMeter();
    try e.planTempo();
    try e.checkOrigins();

    // The BODY is rendered first, because the header comment counts what
    // rendering it found (the roundings, the aggregations, the keys) and
    // the warning comments are the diagnostics it raised.
    var body = try e.renderBody();

    // The text allocates from the RESULT's arena and is never `deinit`ed:
    // the arena moves into the `Result`, so the text it hands back
    // outlives this frame and one `Result.deinit()` frees the lot. The
    // body it was copied from is scratch.
    var out: Io.Writer.Allocating = .init(arena.allocator());
    if (e.map.length != 0) {
        try e.header(&out.writer);
        out.writer.writeAll(body.written()) catch return error.OutOfMemory;
    }

    // The map was collected body-relative; the text the host reads opens
    // with the header, so every span shifts by its length.
    const header_len: usize = out.written().len - body.written().len;
    const entries = try e.finishMap(header_len);

    return .{
        .text = out.written(),
        .diags = diags,
        .counter = e.mapper.counter,
        .aggregated = e.aggregated,
        .meter = .{ e.n, e.d },
        .seconds_mode = e.seconds_mode,
        .landings = try e.landings.toOwnedSlice(arena.allocator()),
        .map = entries,
        .origins = try e.finishOrigins(),
        .arena = arena,
    };
}

// ---- the emitter ----

/// One coalesced tempo segment, in pacer's units.
const TempoForm = struct { tick: i64, bpm: f64 };

/// One document source of an emitted position, before it becomes a
/// `Contribution` — the same fields, with the span named plainly.
const Source = struct {
    span: Diag.Span,
    role: Role,
    /// Whether the span is also one of the MAP's `doc` spans. A phrase
    /// child and the `(place …)` form are (that is what the map already
    /// said); the relation, its tokens, the declaration and the bind are
    /// companion-only — adding them to the map would change its bytes.
    in_map: bool = true,
    edge: ?time.Relations.Edge = null,
    place: ?u32 = null,
    bind: ?u32 = null,
    child: ?u32 = null,
    repeat: ?u32 = null,
};

/// The placement and binding a placed lane's write came from: the two
/// forms' spans, and their ordinals for the contribution's four facts.
const Placed = struct {
    place: u32,
    bind: u32,
    span: Diag.Span,
    bind_span: Diag.Span,
    /// The placement's own `:at` relation, when it has one.
    at_rel: ?time.Relations.Relation = null,
};

/// A half-open range of `map.segments` indices.
const SegRun = struct { start: usize, end: usize };

/// `planTempo`'s answer: the forms to print and, per form, the segment
/// range it coalesced: the run the map's record has to name.
const Planned = struct { forms: []TempoForm, runs: []SegRun };

const Emitter = struct {
    /// The result's arena: the text and the landings, which the `Result`
    /// hands back.
    arena: Allocator,
    /// `exportScore`'s scratch arena, freed before it returns: the tempo
    /// table and every curve's keys, needed only while the text is
    /// written.
    scratch_arena: Allocator,
    doc: *const doc.Doc,
    derived: *const derive.Derived,
    map: *const TimeMap.TimeMap,
    opts: Options,
    diags: *Diag.List,
    hints: []const EaseHint,
    /// Which `:output` members the target runtime advertises.
    outputs: checks.EventOutputs,
    /// Whether the score printed a scalar `:output age` trigger, which
    /// needs pacer 0.3.0 or newer — the header says so once.
    needs_pacer_030: bool = false,

    /// The meter actually emitted.
    n: u8 = 4,
    d: u8 = 4,

    /// The coalesced tempo table, segment 0 excluded.
    tempo: []TempoForm = &.{},
    /// Segment 0's bpm, in pacer's units.
    bpm: f64 = 120,
    seconds_mode: bool = false,
    /// Whether a formula lane's origins have an EXACT lowering in this
    /// score: beats mode and one beat length throughout. False, every
    /// origin was refused at its own form and no lane with one is
    /// emitted (`checkOrigins`).
    origins_exact: bool = true,

    /// The one converter-and-speller; `planTempo` swaps its mode when
    /// the 512 fallback fires, and nothing else in here knows the
    /// difference.
    mapper: pos.Mapper = .{ .mode = .{ .beats = .{ .n = 4, .d = 4 } } },
    landings: std.ArrayList(Landing) = .empty,
    aggregated: u32 = 0,
    keys_before: u32 = 0,
    keys_after: u32 = 0,
    budgeted: bool = false,

    /// The position map, in the result's arena: body-relative until
    /// `exportScore` shifts every text span past the header.
    entries: std.ArrayList(MapEntry) = .empty,
    /// The companion, in the result's arena: built beside `entries` at
    /// each labelled position, and each formula lane's emitted origins.
    writes: std.ArrayList(Write) = .empty,
    origin_records: std.ArrayList(OriginRecord) = .empty,
    /// The `map.segments` range each kept `tempo` form coalesced.
    tempo_runs: []SegRun = &.{},
    /// The transport's `:bpm` run over `map.segments`.
    transport_run: SegRun = .{ .start = 0, .end = 0 },

    // ---- the run ----

    /// The body, rendered into scratch: every form in the order plan 08
    /// prints them, and the map's records against it.
    fn renderBody(self: *Emitter) Error!Io.Writer.Allocating {
        var body: Io.Writer.Allocating = .init(self.scratch_arena);
        try self.checkLength();
        if (self.map.length != 0) {
            try self.transport(&body.writer);
            try self.tempoForms(&body.writer);
            try self.cues(&body.writer);
            try self.scenes(&body.writer);
            try self.laneForms(&body.writer);
            try self.passthrough(&body.writer);
        }
        return body;
    }

    /// The map's text spans, shifted past the header: body-relative
    /// records become coordinates of the text the host reads. Owned by
    /// the result's arena.
    fn finishMap(self: *Emitter, header_len: usize) Error![]MapEntry {
        const entries = try self.entries.toOwnedSlice(self.arena);
        for (entries) |*map_entry| {
            map_entry.text.start += @intCast(header_len);
            map_entry.text.end += @intCast(header_len);
        }
        return entries;
    }

    /// The companion, handed out with the result. Its contributions and
    /// origin records are already the result arena's; this only closes
    /// the two lists. A write's spans index the DOCUMENT, so the header
    /// shift `finishMap` applies to text spans does not touch them.
    fn finishOrigins(self: *Emitter) Error!Origins {
        return .{
            .writes = try self.writes.toOwnedSlice(self.arena),
            .origins = try self.origin_records.toOwnedSlice(self.arena),
        };
    }

    // ---- planning ----

    /// pacer carries ONE meter. Take the document's first; say so when
    /// that is a lie, either because pacer cannot spell it or because
    /// the document changes it later.
    fn chooseMeter(self: *Emitter) Error!void {
        const first = self.map.meters[0];
        if (pos.supportedMeter(first.n, first.d)) {
            self.n = first.n;
            self.d = first.d;
        } else {
            try self.diags.add(
                .export_meter_unsupported,
                .warning,
                self.meterSpan(0),
                "pacer cannot carry [{d} {d}] (meter-component is 1..16 over an exact bar); the " ++
                    "score gets [4 4] and positions in quarter notes, exact, with the bar and " ++
                    "phase lanes wrong from the first bar",
                .{ first.n, first.d },
            );
        }
        self.mapper = .{ .mode = .{ .beats = .{ .n = self.n, .d = self.d } } };

        if (self.map.meters.len > 1) {
            const next = self.map.meters[1];
            try self.diags.add(
                .export_meter_unsupported,
                .warning,
                self.meterSpan(1),
                "meter changes to [{d} {d}] at bar {d}; pacer keeps [{d} {d}]; positions stay " ++
                    "exact, bar/phase lanes drift from there",
                .{ next.n, next.d, next.first_bar, self.n, self.d },
            );
        }
    }

    /// The tempo table, coalesced to something pacer can hold — or the
    /// decision to print seconds instead. The runs each form coalesced
    /// are kept, because the map's records name them; the segments
    /// themselves carry the span of the point that made each one, so a
    /// record's document end is read where the point became a segment
    /// and never paired a second time.
    fn planTempo(self: *Emitter) Error!void {
        const segments = self.map.segments;
        self.bpm = self.pacerBpm(segments[0].us);
        try self.checkBpm(self.bpm, self.tempoSpan(0));

        // Adjacent EQUAL tempi always coalesce: a `T0x` slide's per-tick
        // segments collapse wherever the value repeats.
        var planned = try self.coalesce(segments, 0);
        // Still past the cap: coalesce anything within `--tempo-eps`.
        if (planned.forms.len + 1 > MAX_TEMPO_SEGMENTS) {
            self.freePlanned(planned);
            planned = try self.coalesce(segments, self.opts.tempo_eps);
        }
        if (planned.forms.len + 1 > MAX_TEMPO_SEGMENTS) {
            self.freePlanned(planned);
            self.tempo = &.{};
            self.tempo_runs = &.{};
            // The table is dropped, so the transport's rate is segment
            // 0's alone: that is the one the score still carries.
            self.transport_run = .{ .start = 0, .end = 1 };
            self.seconds_mode = true;
            // pacer reads an `s` literal against `ticks_per_second`,
            // which a score with no `(tempo …)` form derives once from
            // the transport's own `:bpm` — so that is the rate every
            // position from here is spelled against.
            self.mapper = .{
                .mode = .{ .seconds = .{
                    .n = self.n,
                    .tps = pos.ticksPerSecond(self.bpm, self.n),
                    .map = self.map,
                } },
                .counter = self.mapper.counter,
            };
            try self.diags.add(
                .export_tempo_budget,
                .warning,
                self.tempoSpan(0),
                "{d} tempo segments is past pacer's {d} even within {d} bpm; the score drops " ++
                    "its tempo table and prints every position in seconds",
                .{ segments.len, MAX_TEMPO_SEGMENTS, self.opts.tempo_eps },
            );
            return;
        }
        self.tempo = planned.forms;
        self.tempo_runs = planned.runs;
        // Everything before the first form coalesced into segment 0, so
        // the transport's `:bpm` ran over that whole prefix; with no form
        // at all, over every segment.
        self.transport_run = if (planned.runs.len > 0)
            .{ .start = 0, .end = planned.runs[0].start }
        else
            .{ .start = 0, .end = segments.len };
        for (planned.forms, 0..) |form, i| try self.checkBpm(form.bpm, self.tempoSpan(i + 1));
    }

    fn freePlanned(self: *Emitter, planned: Planned) void {
        self.scratch_arena.free(planned.forms);
        self.scratch_arena.free(planned.runs);
    }

    /// Whether every formula lane's origins have an EXACT lowering, said
    /// once per origin when they do not. pacer's `beat` is the musical
    /// beat only in beats mode, and only while every meter segment keeps
    /// the emitted meter's denominator (a `4/4` → `3/4` change does, a
    /// `4/4` → `7/8` change does not). Either failure leaves the lane
    /// unemitted: an unlowered `(since …)` would make pacer refuse the
    /// whole score.
    fn checkOrigins(self: *Emitter) Error!void {
        var any = false;
        for (self.doc.lanes) |lane| {
            if (lane.origins.len != 0) any = true;
        }
        if (!any) return;

        switch (self.mapper.mode) {
            .beats => {},
            .seconds => {
                self.origins_exact = false;
                for (self.doc.lanes) |lane| for (lane.origins) |origin| {
                    try self.diags.add(
                        .origin_unsupported,
                        .err,
                        origin.span,
                        "this score's positions ride pacer's seconds fallback, where beat is " ++
                            "not a musical beat",
                        .{},
                    );
                };
                return;
            },
        }
        const change = self.firstBeatChange() orelse return;
        self.origins_exact = false;
        for (self.doc.lanes) |lane| for (lane.origins) |origin| {
            try self.diags.add(
                .origin_unsupported,
                .err,
                origin.span,
                "the meter's beat changes length at bar {d} ({d} to {d}); pacer keeps one, " ++
                    "so a musical origin has no exact lowering here",
                .{ change.first_bar, self.d, change.d },
            );
        };
    }

    /// The first meter segment whose denominator differs from the emitted
    /// meter's, or null when every segment keeps it.
    fn firstBeatChange(self: *const Emitter) ?TimeMap.MeterSeg {
        for (self.map.meters) |m| {
            if (m.d != self.d) return m;
        }
        return null;
    }

    /// Segments 1.. whose bpm differs from the last KEPT one by more
    /// than `eps`. `eps == 0` is the always-on adjacent-equal collapse.
    /// Each kept form's run starts at its OWN segment and runs to where
    /// the next form begins: a skipped segment matched the rate before
    /// it, so it belongs to the form the rate came from, not to the one
    /// that follows.
    ///
    /// The runs are kept because the map's records name them, and the
    /// document end of such a record is read from each segment's own
    /// `span`: `TimeMap.derive` retains the authored point's span where
    /// the point became a segment, so the pairing is never walked again.
    fn coalesce(self: *Emitter, segments: []const TimeMap.Segment, eps: f64) Error!Planned {
        var out: std.ArrayList(TempoForm) = .empty;
        errdefer out.deinit(self.scratch_arena);
        var runs: std.ArrayList(SegRun) = .empty;
        errdefer runs.deinit(self.scratch_arena);
        var last = self.bpm;
        for (segments[1..], 1..) |seg, j| {
            const bpm = self.pacerBpm(seg.us);
            if (@abs(bpm - last) <= eps) continue;
            // The form before this one ends where this segment begins.
            if (runs.items.len > 0) runs.items[runs.items.len - 1].end = j;
            try out.append(self.scratch_arena, .{ .tick = seg.tick, .bpm = bpm });
            try runs.append(self.scratch_arena, .{ .start = j, .end = segments.len });
            last = bpm;
        }
        return .{
            .forms = try out.toOwnedSlice(self.scratch_arena),
            .runs = try runs.toOwnedSlice(self.scratch_arena),
        };
    }

    fn pacerBpm(self: *const Emitter, us: f64) f64 {
        return pos.pacerBpm(TimeMap.US_PER_MINUTE / us, self.d);
    }

    fn checkBpm(self: *Emitter, bpm: f64, span: Diag.Span) Error!void {
        if (pos.inBpmRange(bpm)) return;
        try self.diags.add(
            .export_bpm_out_of_range,
            .err,
            span,
            "{d} beats per minute is outside pacer's bpm-value bound of 1..1000 — a pacer score " ++
                "has no spelling for this tempo under [{d} {d}]",
            .{ bpm, self.n, self.d },
        );
    }

    // ---- the header ----

    fn header(self: *Emitter, w: *Io.Writer) Error!void {
        const source = if (self.opts.source_name.len != 0) self.opts.source_name else "(unnamed)";
        const conductor = blk: {
            const id = self.doc.conductor orelse break :blk "none";
            const anchor = self.doc.anchorById(id) orelse break :blk id;
            break :blk anchor.file;
        };
        try pr(w, "; exported from {s} (conductor: {s}, {d} lanes, {d} sections) " ++
            "by tempura {s}\n", .{
            source,
            conductor,
            self.doc.lanes.len,
            self.doc.sections.len,
            self.opts.version,
        });
        const c = self.mapper.counter;
        try pr(w, "; positions: {d} rounded (max {d}b), durations: {d} rounded (max {d}b); " ++
            "onsets: {d} aggregated\n", .{
            c.rounded,
            c.max_err_beats,
            c.durations_rounded,
            c.max_dur_err_beats,
            self.aggregated,
        });
        if (self.budgeted) try pr(w, "; curve keys: {d} → {d} within eps {d}\n", .{
            self.keys_before,
            self.keys_after,
            self.opts.eps,
        });
        for (self.diags.items()) |diag| {
            const label = switch (diag.severity) {
                .err => "error",
                .warning => "warning",
                .info => "note",
            };
            try pr(w, "; {s}: {s}\n", .{ label, diag.message });
        }
        // A scalar `:output age` trigger is 0.3.0's spelling; a score
        // without one keeps exactly the header it always had.
        if (self.needs_pacer_030) try pr(
            w,
            "; needs pacer 0.3.0 or newer: a scalar :output age trigger has no earlier spelling\n",
            .{},
        );
    }

    // ---- the forms ----

    fn checkLength(self: *Emitter) Error!void {
        if (self.map.length == 0) try self.diags.add(
            .export_zero_length,
            .err,
            self.doc.length_span,
            "timeline length is zero; pacer requires a positive transport duration; " ++
                "set a positive :length to export this score",
            .{},
        );
    }

    fn transport(self: *Emitter, w: *Io.Writer) Error!void {
        try pr(w, "(transport :bpm ", .{});
        const bpm_at = w.buffered().len;
        try bpmText(w, self.bpm);
        try self.entry(w, bpm_at, try self.runSpans(self.transport_run));

        try pr(w, " :meter ", .{});
        const meter_at = w.buffered().len;
        try pr(w, "[{d} {d}]", .{ self.n, self.d });
        try self.entry(w, meter_at, try self.meterSources());

        try pr(w, " :dur ", .{});
        const dur_at = w.buffered().len;
        try self.duration(w, 0, self.map.length);
        try self.entry(w, dur_at, try self.spanSources(self.doc.length_span));

        try pr(w, " :end ", .{});
        const end_at = w.buffered().len;
        try pr(w, "{t}", .{self.map.end});
        try self.entry(w, end_at, try self.spanSources(self.doc.end_span));

        try pr(w, ")\n", .{});
    }

    fn tempoForms(self: *Emitter, w: *Io.Writer) Error!void {
        for (self.tempo, self.tempo_runs) |form, run| {
            const spans = try self.runSpans(run);
            try pr(w, "(tempo :at ", .{});
            const at = w.buffered().len;
            try self.position(w, form.tick);
            try self.entrySources(w, at, try self.roleSources(spans, .tempo));
            try pr(w, " :bpm ", .{});
            const bpm_at = w.buffered().len;
            try bpmText(w, form.bpm);
            try self.entrySources(w, bpm_at, try self.roleSources(spans, .tempo));
            try pr(w, ")\n", .{});
        }
    }

    /// A cue is a POINT, and pacer has no form for one — so it is a
    /// comment naming the bar it sits in (plan 08, "Sections → scenes").
    /// The record points at the comment's bytes and at the `(cue …)` node
    /// the comment came from. A cue with an `:id` is a landmark an
    /// `(at-cue …)` lands on, so the comment names the id first; a cue
    /// without one reads exactly as it always did.
    fn cues(self: *Emitter, w: *Io.Writer) Error!void {
        for (self.derived.cues, 0..) |c, i| {
            const at = w.buffered().len;
            const bar_here = self.map.barOf(c.at).bar;
            if (self.derived.relations.cues[i].id) |id| {
                try pr(w, "; cue {s} \"{s}\" — bar {d}", .{ id, c.name, bar_here });
            } else {
                try pr(w, "; cue \"{s}\" — bar {d}", .{ c.name, bar_here });
            }
            var srcs: std.ArrayList(Source) = .empty;
            try srcs.append(self.scratch_arena, .{
                .span = self.doc.cues[i].span,
                .role = .cue,
            });
            if (self.derived.relations.cues[i].at.rel) |r| {
                try self.relationSources(r, &srcs);
            }
            try self.entrySources(w, at, srcs.items);
            try pr(w, "\n", .{});
        }
    }

    fn scenes(self: *Emitter, w: *Io.Writer) Error!void {
        var width: usize = 0;
        for (self.derived.sections) |s| width = @max(width, s.name.len);
        for (self.derived.sections, 0..) |s, i| {
            const span = self.doc.sections[i].span;
            try pr(w, "(scene :name {s}", .{s.name});
            w.splatByteAll(' ', width - s.name.len) catch return error.OutOfMemory;
            try pr(w, " :at ", .{});
            const at = w.buffered().len;
            try self.position(w, s.at);
            const start = &self.derived.relations.sections[i].start;
            var start_srcs: std.ArrayList(Source) = .empty;
            try start_srcs.append(self.scratch_arena, .{ .span = span, .role = .section });
            if (start.rel) |r| try self.relationSources(r, &start_srcs);
            try self.entrySources(w, at, start_srcs.items);
            try pr(w, " :dur ", .{});
            const dur_at = w.buffered().len;
            try self.duration(w, s.at, s.dur);
            const end = &self.derived.relations.sections[i].end;
            var end_srcs: std.ArrayList(Source) = .empty;
            try end_srcs.append(self.scratch_arena, .{ .span = span, .role = .section });
            if (end.rel) |r| try self.relationSources(r, &end_srcs);
            try self.entrySources(w, dur_at, end_srcs.items);
            try pr(w, ")\n", .{});
        }
    }

    /// Every writer in DOCUMENT order: for each lane position, the
    /// placements that sit just before it (`lane_offset`), binds in
    /// binding order, then the declared lane itself. That is the order the
    /// baseline score has always had, and what makes a placement between
    /// two lanes print between them.
    fn laneForms(self: *Emitter, w: *Io.Writer) Error!void {
        var i: usize = 0;
        while (i <= self.doc.lanes.len) : (i += 1) {
            for (self.doc.places, 0..) |place, pi| {
                if (@as(usize, place.lane_offset) != i) continue;
                for (place.binds, 0..) |bind, bi| {
                    const index = self.placedLane(@intCast(pi), @intCast(bi)) orelse continue;
                    try self.placedForm(w, place, bind, index, @intCast(pi), @intCast(bi));
                }
            }
            if (i == self.doc.lanes.len) break;
            try self.declaredForm(w, &self.doc.lanes[i], &self.derived.lanes[i], i);
        }
    }

    /// One declared `(lane …)`.
    fn declaredForm(
        self: *Emitter,
        w: *Io.Writer,
        lane: *const doc.Lane,
        index: *const derive.LaneIndex,
        lane_index: usize,
    ) Error!void {
        switch (lane.kind) {
            .notes => try self.triggerForm(w, lane.target, lane.span, index, null),
            .curve => try self.trackForm(w, lane.target, lane.span, lane.range, index, null),
            .query => {
                const src = lane.query_src orelse return;
                try pr(w, "(track :target {s} :pattern {s})\n", .{ lane.target, src });
            },
            .formula => try self.formulaForm(w, lane, lane_index),
            // A loaded document never has a root events lane (the loader
            // refuses it), and a hand-built one writes nothing: its points
            // are placed by a `(place …)`. Said rather than dropped in
            // silence.
            .events => try self.diags.add(
                .events_lane_unplaced,
                .err,
                lane.span,
                "the events lane '{s}' is at the timeline's root; point events write through " ++
                    "the target a (place …) binds them to, so this lane writes nothing",
                .{lane.name},
            ),
        }
    }

    fn formulaForm(
        self: *Emitter,
        w: *Io.Writer,
        lane: *const doc.Lane,
        lane_index: usize,
    ) Error!void {
        const src = lane.expr_src orelse return;
        // A lane that never named an origin prints exactly as it always
        // has. One that named any is lowered, and answers nothing when it
        // must not be emitted: the load dropped one of its origins (the
        // form is still in the text) or its window quantized shut.
        if (lane.origins.len != 0 and !self.origins_exact) return;
        const lowered = (try origins.lower(
            self.scratch_arena,
            lane,
            &self.mapper,
            self.diags,
        )) orelse {
            if (lane.origins.len == 0 and !lane.origins_dropped) {
                try pr(w, "(track :target {s} :expr {s})\n", .{ lane.target, src });
            }
            return;
        };
        try pr(w, "(track :target {s} :expr {s})\n", .{ lane.target, lowered });
        // The lane was emitted and every origin was lowered: that is the
        // one condition a record rides on. An origin the load dropped or
        // the lowering refused has no record, because nothing of it
        // reached the score.
        for (lane.origins) |origin| {
            try self.origin_records.append(self.arena, .{
                .lane = @intCast(lane_index),
                .kind = origin.kind,
                .outside = origin.outside,
                .from = self.landmarkOf(origin.from, origin.from_tick),
                .until = if (origin.until) |u|
                    self.landmarkOf(u, origin.until_tick)
                else
                    null,
            });
        }
    }

    /// One resolved relation as the companion's landmark.
    fn landmarkOf(self: *const Emitter, r: time.Relations.Relation, tick: i64) Landmark {
        return .{
            .tick = tick,
            .edge = r.edge,
            .form = r.span,
            .target = r.target_span,
            .offset = r.offset_span,
            .declaration = self.declarationSpan(r),
        };
    }

    /// The derivation lane one bind of one placement wrote, or null when
    /// the bind placed nothing (a name the phrase does not declare).
    fn placedLane(
        self: *const Emitter,
        place: u32,
        bind: u32,
    ) ?*const derive.LaneIndex {
        for (self.derived.lanes[self.doc.lanes.len..]) |*index| {
            if (std.meta.activeTag(index.owner) != .placed) continue;
            if (index.owner.placed.place == place and index.owner.placed.bind == bind) return index;
        }
        return null;
    }

    /// One bind of a placement: the phrase lane's content, on the bind's
    /// target, with the placement's span beside each child's.
    fn placedForm(
        self: *Emitter,
        w: *Io.Writer,
        place: doc.Place,
        bind: doc.Bind,
        index: *const derive.LaneIndex,
        place_index: u32,
        bind_index: u32,
    ) Error!void {
        const placed: Placed = .{
            .place = place_index,
            .bind = bind_index,
            .span = place.span,
            .bind_span = bind.span,
            .at_rel = place.at_rel,
        };
        switch (index.kind) {
            .notes => try self.triggerForm(w, bind.target, bind.span, index, placed),
            .curve => try self.trackForm(
                w,
                bind.target,
                bind.span,
                self.phraseRange(place.phrase, bind.lane),
                index,
                placed,
            ),
            .events => try self.eventForms(w, bind, index, placed),
            // A placement of a computed lane is refused at load and
            // derives no lane; nothing to print.
            .query, .formula => {},
        }
    }

    /// The `:range` of the phrase lane a bind places — the one fact
    /// `curveAs` reads off a lane. A missing lane never reaches here: it
    /// derives no placement lane.
    fn phraseRange(
        self: *const Emitter,
        phrase_name: []const u8,
        lane_name: []const u8,
    ) ?[2]f32 {
        const phrase = self.doc.phraseByName(phrase_name) orelse return null;
        for (phrase.lanes) |lane| {
            if (std.mem.eql(u8, lane.name, lane_name)) return lane.range;
        }
        return null;
    }

    /// A notes lane's `(trigger …)` and, with `--velocity`, its `-vel`
    /// track. `extra` is a placement's span when one placed the content.
    fn triggerForm(
        self: *Emitter,
        w: *Io.Writer,
        target: []const u8,
        span: Diag.Span,
        index: *const derive.LaneIndex,
        placed: ?Placed,
    ) Error!void {
        // In the RESULT's arena and never freed on its own: the ticks move
        // into the landing below (what the node suite reads back through
        // the real driver), and the velocities ride along with them.
        const t = try lanes.triggers(self.arena, index.onsets, &self.mapper);
        // pacer refuses an empty `:at` list (`trigger_invalid`), so a
        // lane with nothing on it is a lane with no form.
        if (t.ticks.len == 0) return;
        self.aggregated +|= t.aggregated;
        try self.landings.append(self.arena, .{ .target = target, .ticks = t.ticks });

        if (t.ticks.len > MAX_ONSETS) try self.diags.add(
            .export_onset_budget,
            .warning,
            span,
            "lane {s} carries {d} onsets, past pacer's parked :at-list cap of {d}; every one of " ++
                "them is emitted",
            .{ index.name, t.ticks.len, MAX_ONSETS },
        );

        try pr(w, "(trigger :target {s} :at [", .{target});
        for (t.ticks, 0..) |tick, i| {
            if (i != 0) w.writeByte(' ') catch return error.OutOfMemory;
            const at = w.buffered().len;
            try self.pacerPosition(w, tick);
            // The merged set, kept by `lanes.triggers`: every onset this
            // one event was built from, each with its origin.
            try self.entrySources(w, at, try self.triggerSources(t, i, index, placed));
        }
        try pr(w, "])\n", .{});

        if (!self.opts.velocity) return;
        try pr(w, "(track :target {s}-vel\n", .{target});
        for (t.ticks, t.vel, 0..) |tick, vel, i| {
            try pr(w, "  (key :at ", .{});
            const at = w.buffered().len;
            try self.pacerPosition(w, tick);
            try self.entrySources(w, at, try self.triggerSources(t, i, index, placed));
            try pr(w, " :value {d} :ease hold)", .{@as(f32, @floatFromInt(vel)) / 127.0});
            try pr(w, "{s}\n", .{if (i + 1 == t.ticks.len) ")" else ""});
        }
    }

    /// An events lane's two root-level writers: the idle track that holds
    /// the target before the first onset, then pacer's native trigger.
    /// The trigger has NO `:output` for `packet` — the pre-0.3.0 spelling,
    /// which loads on a 0.2.0 runtime — and `:output age` for `age`.
    fn eventForms(
        self: *Emitter,
        w: *Io.Writer,
        bind: doc.Bind,
        index: *const derive.LaneIndex,
        placed: Placed,
    ) Error!void {
        const output = bind.output orelse return;
        // The exporter asks the manifest itself (`exportScoreWithOutputs`):
        // a runtime without `age` refuses the score, and neither writer
        // goes out.
        if (output == .age and !self.outputs.age) {
            try self.diags.add(
                .event_output_unsupported,
                .err,
                bind.output_span,
                "the mirrored pacer manifest does not advertise :output age, so a runtime built " ++
                    "from it would refuse this score",
                .{},
            );
            return;
        }
        const idle = bind.idle orelse return;
        try self.idleForm(w, bind.target, bind.idle_span, idle, placed);

        const t = try lanes.triggers(self.arena, index.onsets, &self.mapper);
        if (t.ticks.len == 0) {
            try self.diags.add(
                .event_schedule_empty,
                .warning,
                bind.span,
                "the events lane {s} places no onset that survives quantization, so only its " ++
                    "idle writer is emitted",
                .{index.name},
            );
            return;
        }

        try self.eventCollision(bind, index, t);
        try self.landings.append(self.arena, .{ .target = bind.target, .ticks = t.ticks });
        if (t.ticks.len > MAX_ONSETS) try self.diags.add(
            .export_onset_budget,
            .warning,
            bind.span,
            "lane {s} carries {d} onsets, past pacer's parked :at-list cap of {d}; every one of " ++
                "them is emitted",
            .{ index.name, t.ticks.len, MAX_ONSETS },
        );

        try pr(w, "(trigger :target {s} :at [", .{bind.target});
        for (t.ticks, 0..) |tick, i| {
            if (i != 0) w.writeByte(' ') catch return error.OutOfMemory;
            const at = w.buffered().len;
            try self.pacerPosition(w, tick);
            try self.entrySources(w, at, try self.triggerSources(t, i, index, placed));
        }
        if (output == .age) {
            self.needs_pacer_030 = true;
            try pr(w, "] :output age)\n", .{});
        } else {
            try pr(w, "])\n", .{});
        }
    }

    /// The idle writer that stands before an events lane's first onset: a
    /// track holding one key at 0bar, its value the bind's `:idle` as a
    /// keyframe prints it. The key's document node is the `:idle` value.
    fn idleForm(
        self: *Emitter,
        w: *Io.Writer,
        target: []const u8,
        span: Diag.Span,
        idle: doc.Idle,
        placed: Placed,
    ) Error!void {
        try pr(w, "(track :target {s}\n  (key :at ", .{target});
        const at = w.buffered().len;
        try self.position(w, 0);
        // The key's node is the bind's `:idle` value, which no role names;
        // the placement and binding that put it there are what the write
        // answers.
        var srcs: std.ArrayList(Source) = .empty;
        try srcs.append(self.scratch_arena, .{ .span = span, .role = .none });
        try srcs.append(self.scratch_arena, .{
            .span = placed.span,
            .role = .placement,
            .place = placed.place,
            .in_map = false,
        });
        try srcs.append(self.scratch_arena, .{
            .span = placed.bind_span,
            .role = .binding,
            .place = placed.place,
            .bind = placed.bind,
            .in_map = false,
        });
        try self.entrySources(w, at, srcs.items);
        try pr(w, " :value ", .{});
        try value(w, .{
            .tick = 0,
            .value = idle.value,
            .ncomp = idle.ncomp,
            .ease = "hold",
        });
        try pr(w, " :ease hold))\n", .{});
    }

    /// `event_collision`, once for the lane, when quantization merged two
    /// onsets onto one pacer tick: how many, and where the first merge
    /// landed. Every merged tick keeps every source in the map.
    fn eventCollision(
        self: *Emitter,
        bind: doc.Bind,
        index: *const derive.LaneIndex,
        t: lanes.Trigger,
    ) Error!void {
        if (t.aggregated == 0) return;
        var first: i64 = 0;
        for (t.ticks, 0..) |tick, i| {
            if (t.sourcesAt(i).len > 1) {
                first = tick;
                break;
            }
        }
        const at = try self.spellPacer(first);
        try self.diags.add(
            .event_collision,
            .warning,
            bind.span,
            "the events lane {s} merges {d} event(s) onto a tick another already holds; the " ++
                "first is at {s}, and each fires as one",
            .{ index.name, t.aggregated, at },
        );
    }

    fn trackForm(
        self: *Emitter,
        w: *Io.Writer,
        target: []const u8,
        span: Diag.Span,
        range: ?[2]f32,
        index: *const derive.LaneIndex,
        placed: ?Placed,
    ) Error!void {
        var c = try lanes.curveAs(
            self.scratch_arena,
            index,
            range,
            span,
            self.hints,
            &self.mapper,
            .{
                .eps = self.opts.eps,
                .ease_linear = self.opts.ease_linear,
                .no_hints = self.opts.no_hints,
            },
            self.diags,
        );
        defer c.deinit(self.scratch_arena);
        if (c.keys.len == 0) return;

        if (index.bound) {
            self.budgeted = true;
            self.keys_before +|= c.source_steps;
            self.keys_after +|= @intCast(c.keys.len);
        }
        if (c.keys.len > self.opts.max_keys_per_track) try self.diags.add(
            .export_key_budget,
            .warning,
            span,
            "lane {s} prints {d} keys, past --max-keys-per-track {d} (pacer holds {d} across " ++
                "the score)",
            .{ index.name, c.keys.len, self.opts.max_keys_per_track, 4096 },
        );

        try pr(w, "(track :target {s}\n", .{target});
        for (c.keys, 0..) |key, i| {
            try pr(w, "  (key :at ", .{});
            const at = w.buffered().len;
            try self.pacerPosition(w, key.tick);
            const role: Role = if (index.bound) .lane else .keyframe;
            var srcs: std.ArrayList(Source) = .empty;
            try self.appendPhraseSource(&srcs, c.sources[i], role, c.origins[i], index);
            try self.appendPlaced(&srcs, placed);
            try self.entrySources(w, at, srcs.items);
            try pr(w, " :value ", .{});
            try value(w, key);
            try pr(w, " :ease {s}){s}\n", .{ key.ease, if (i + 1 == c.keys.len) ")" else "" });
        }
    }

    /// The sources of one kept trigger tick: every onset that merged onto
    /// it, each labelled with its origin, plus the placement and binding
    /// that decided the target when a `(place …)` did.
    fn triggerSources(
        self: *Emitter,
        t: lanes.Trigger,
        i: usize,
        index: *const derive.LaneIndex,
        placed: ?Placed,
    ) Error![]const Source {
        const role: Role = if (index.kind == .events) .event else .note;
        var srcs: std.ArrayList(Source) = .empty;
        for (t.sourcesAt(i), t.originsAt(i)) |span, origin| {
            try self.appendPhraseSource(&srcs, span, role, origin, index);
        }
        try self.appendPlaced(&srcs, placed);
        return srcs.items;
    }

    /// The placement and binding a placed write came from — the two forms
    /// that decided where it landed and what it writes.
    fn appendPlaced(self: *Emitter, out: *std.ArrayList(Source), placed: ?Placed) Error!void {
        const p = placed orelse return;
        try out.append(self.scratch_arena, .{
            .span = p.span,
            .role = .placement,
            .place = p.place,
        });
        // The `(place …)`'s own `:at`, the form that put the whole write
        // where it is — companion-only, since the map names the placement
        // by its form and its child.
        if (p.at_rel) |r| try self.relationSources(r, out);
        try out.append(self.scratch_arena, .{
            .span = p.bind_span,
            .role = .binding,
            .place = p.place,
            .bind = p.bind,
            .in_map = false,
        });
    }

    /// One item's own span, labelled, with what placed it: a `(place …)`'s
    /// binding and phrase child, a legacy clip's clip index and repeat, or
    /// (a native item) nothing beyond the item itself. A relation that
    /// positioned the item, and a legacy clip's own form, follow it.
    fn appendPhraseSource(
        self: *Emitter,
        out: *std.ArrayList(Source),
        span: Diag.Span,
        role: Role,
        origin: derive.Origin,
        index: *const derive.LaneIndex,
    ) Error!void {
        var src: Source = .{ .span = span, .role = role };
        switch (origin) {
            .none => {},
            .clip => |c| {
                src.place = c.clip;
                src.child = c.child;
                src.repeat = c.repeat;
            },
            .placed => |p| {
                src.place = p.place;
                src.bind = p.bind;
                src.child = p.child;
                src.repeat = p.repeat;
            },
        }
        try out.append(self.scratch_arena, src);
        if (self.relationForSpan(span)) |r| try self.relationSources(r, out);
        switch (origin) {
            .clip => |c| {
                const doc_lane: usize = switch (index.owner) {
                    .lane => |lane| lane,
                    .placed => return,
                };
                if (c.clip >= self.doc.lanes[doc_lane].clips.len) return;
                const clip = self.doc.lanes[doc_lane].clips[c.clip];
                try out.append(self.scratch_arena, .{
                    .span = clip.span,
                    .role = .clip,
                    .place = c.clip,
                    .in_map = false,
                });
                if (clip.at_rel) |r| try self.relationSources(r, out);
            },
            .none, .placed => {},
        }
    }

    /// The four contributions a relation adds to the write it positioned:
    /// the form, the landmark's token, the offset's (when one was
    /// written), and the form that declares the landmark — each with the
    /// edge it lands on.
    fn relationSources(
        self: *Emitter,
        r: time.Relations.Relation,
        out: *std.ArrayList(Source),
    ) Error!void {
        try out.append(self.scratch_arena, .{
            .span = r.span,
            .role = .relation,
            .edge = r.edge,
            .in_map = false,
        });
        try out.append(self.scratch_arena, .{
            .span = r.target_span,
            .role = .landmark_token,
            .edge = r.edge,
            .in_map = false,
        });
        if (r.offset_span.end > r.offset_span.start) {
            try out.append(self.scratch_arena, .{
                .span = r.offset_span,
                .role = .offset,
                .edge = r.edge,
                .in_map = false,
            });
        }
        const decl = self.declarationSpan(r);
        if (decl.end > decl.start) {
            try out.append(self.scratch_arena, .{
                .span = decl,
                .role = .landmark,
                .edge = r.edge,
                .in_map = false,
            });
        }
    }

    /// The relation slot a native item's own span carries, when one
    /// positioned it — a note's, keyframe's or clip's `:at`. The table is
    /// the derivation's, so the lookup reads what the resolver settled.
    fn relationForSpan(self: *const Emitter, span: Diag.Span) ?time.Relations.Relation {
        for (self.derived.relations.content) |slot| {
            switch (slot.kind) {
                .note, .keyframe, .clip => {},
                .place, .origin_from, .origin_until => continue,
            }
            if (slot.span.start == span.start and slot.span.end == span.end) return slot.rel;
        }
        return null;
    }

    /// The form that declares the landmark `r` names: a cue's `:id` for an
    /// `at-cue`, else the first section of that name — the one the
    /// resolver settled it against.
    fn declarationSpan(self: *const Emitter, r: time.Relations.Relation) Diag.Span {
        if (r.edge.namesCue()) {
            for (self.doc.cues) |c| {
                const id = c.id orelse continue;
                if (std.mem.eql(u8, id, r.target)) return c.span;
            }
            return .{ .start = 0, .end = 0 };
        }
        for (self.doc.sections) |s| {
            if (std.mem.eql(u8, s.name, r.target)) return s.span;
        }
        return .{ .start = 0, .end = 0 };
    }

    /// `spans` labelled with one role — a coalesced tempo run's points.
    fn roleSources(self: *Emitter, spans: []const Diag.Span, role: Role) Error![]const Source {
        const out = try self.scratch_arena.alloc(Source, spans.len);
        for (spans, out) |span, *s| s.* = .{ .span = span, .role = role };
        return out;
    }

    /// One pacer position as text, for a diagnostic that names a tick.
    fn spellPacer(self: *Emitter, tick: i64) Error![]const u8 {
        var buf: [pos.spell_buf_len]u8 = undefined;
        var fixed = std.Io.Writer.fixed(&buf);
        self.mapper.spell(&fixed, tick) catch return error.OutOfMemory;
        return self.scratch_arena.dupe(u8, fixed.buffered());
    }

    /// Every pacer root, verbatim, with the comments that rode above it
    /// — minus the two that would keep the emitted text from loading.
    fn passthrough(self: *Emitter, w: *Io.Writer) Error!void {
        for (self.doc.passthrough) |p| {
            if (std.mem.eql(u8, p.head, "transport") or std.mem.eql(u8, p.head, "tempo")) {
                try self.diags.add(
                    .passthrough_conducts,
                    .err,
                    p.span,
                    "tempura emits ({s} …) itself at export; this pass-through root is dropped " ++
                        "so the score still loads",
                    .{p.head},
                );
                continue;
            }
            if (std.mem.eql(u8, p.head, "scene")) {
                // The bridge's own reader: the exporter may be handed a
                // document the bridge never saw (the edit engine builds
                // them too), so it asks rather than trusting a check ran.
                if (doc.checks.sceneName(p.text)) |name| {
                    if (self.hasSection(name)) {
                        try self.diags.add(
                            .scene_duplicate,
                            .err,
                            p.span,
                            "a (section :name {s} …) already exports to a scene of that name; " ++
                                "this pass-through scene is dropped so the score still loads",
                            .{name},
                        );
                        continue;
                    }
                }
            }
            for (p.comments) |c| try pr(w, "{s}\n", .{c});
            // The form's own bytes, copied verbatim: a pass-through root
            // maps to itself, 1:1, and the newline is not its text.
            const at = w.buffered().len;
            try pr(w, "{s}", .{p.text});
            try self.entry(w, at, try self.spanSources(p.span));
            try pr(w, "\n", .{});
        }
    }

    // ---- the map ----

    /// Record one emitted position: everything the writer buffered since
    /// `text_start` is its span in the score, and `doc_spans` names the
    /// document node(s) it came from. Body-relative; `exportScore` shifts
    /// the text spans past the header at assembly. A position no document
    /// node can name (a supplied tempo segment, a constructed `Doc` with
    /// no source text) is not recorded, because the record would bind
    /// nothing.
    fn entry(
        self: *Emitter,
        w: *const Io.Writer,
        text_start: usize,
        doc_spans: []const Diag.Span,
    ) Error!void {
        const text_end = w.buffered().len;
        if (text_end <= text_start or doc_spans.len == 0) return;
        try self.entries.append(self.arena, .{
            .text = .{ .start = @intCast(text_start), .end = @intCast(text_end) },
            .doc = try self.arena.dupe(Diag.Span, doc_spans),
        });
    }

    /// Record one emitted position with the companion's contributions:
    /// the map keeps `sources`' non-empty spans (as `entry` would), and
    /// the companion keeps one `Contribution` per non-empty source. A
    /// write exists only when some contribution is labelled — an entry
    /// with nothing to add (role `none` alone) stays out of `writes`.
    fn entrySources(
        self: *Emitter,
        w: *const Io.Writer,
        text_start: usize,
        sources: []const Source,
    ) Error!void {
        const text_end = w.buffered().len;
        if (text_end <= text_start) return;
        var map_spans: usize = 0;
        var total: usize = 0;
        for (sources) |s| {
            if (s.span.end <= s.span.start) continue;
            total += 1;
            if (s.in_map) map_spans += 1;
        }
        if (map_spans == 0 or total == 0) return;
        const idx: u32 = @intCast(self.entries.items.len);
        const docs = try self.arena.alloc(Diag.Span, map_spans);
        const contribs = try self.arena.alloc(Contribution, total);
        var d: usize = 0;
        var c: usize = 0;
        var labelled = false;
        for (sources) |s| {
            if (s.span.end <= s.span.start) continue;
            if (s.in_map) {
                docs[d] = s.span;
                d += 1;
            }
            contribs[c] = .{
                .span = s.span,
                .role = s.role,
                .edge = s.edge,
                .place = s.place,
                .bind = s.bind,
                .child = s.child,
                .repeat = s.repeat,
            };
            if (s.role != .none) labelled = true;
            c += 1;
        }
        try self.entries.append(self.arena, .{
            .text = .{ .start = @intCast(text_start), .end = @intCast(text_end) },
            .doc = docs,
        });
        if (!labelled) return;
        try self.writes.append(self.arena, .{ .entry = idx, .contributions = contribs });
    }

    /// One span as a one-entry slice in the scratch arena, or none when
    /// the span is empty (a constructed node with no source text).
    fn spanSources(self: *Emitter, span: Diag.Span) Error![]const Diag.Span {
        if (span.end <= span.start) return &.{};
        const out = try self.scratch_arena.alloc(Diag.Span, 1);
        out[0] = span;
        return out;
    }

    /// The document spans behind one coalesced run of tempo segments:
    /// each segment's own span, the authored point the map retained when
    /// the point became a segment, skipping supplied segments. On a
    /// conducted document the run's source is the `(anchor …)` node that
    /// owns the file the tempo came from.
    fn runSpans(self: *Emitter, run: SegRun) Error![]const Diag.Span {
        if (self.doc.tempo.len == 0) {
            const anchor = self.conductorSpan() orelse return &.{};
            return self.spanSources(anchor);
        }
        var n: usize = 0;
        for (self.map.segments[run.start..run.end]) |seg| {
            if (seg.span.end > seg.span.start) n += 1;
        }
        const out = try self.scratch_arena.alloc(Diag.Span, n);
        var i: usize = 0;
        for (self.map.segments[run.start..run.end]) |seg| {
            if (seg.span.end > seg.span.start) {
                out[i] = seg.span;
                i += 1;
            }
        }
        return out;
    }

    /// The transport's `:meter` source: the document's first meter point,
    /// or the conductor's anchor when the meter is the file's.
    fn meterSources(self: *Emitter) Error![]const Diag.Span {
        if (self.doc.meter.len > 0) return self.spanSources(self.doc.meter[0].span);
        const anchor = self.conductorSpan() orelse return &.{};
        return self.spanSources(anchor);
    }

    /// The conductor anchor's own span, when the document names one.
    fn conductorSpan(self: *const Emitter) ?Diag.Span {
        const id = self.doc.conductor orelse return null;
        const anchor = self.doc.anchorById(id) orelse return null;
        if (anchor.span.end <= anchor.span.start) return null;
        return anchor.span;
    }

    // ---- positions ----

    /// A TEMPURA tick, printed: onto pacer's grid (counted), then
    /// spelled in this score's unit.
    fn position(self: *Emitter, w: *Io.Writer, tick: i64) Error!void {
        return self.pacerPosition(w, self.mapper.position(tick));
    }

    /// A DURATION, printed: the span of `[at, at + dur)` on pacer's
    /// grid, then spelled. Never the span of `[0, dur)` — under a tempo
    /// map those differ, and the seconds fallback exists precisely
    /// because the tempo is not constant.
    fn duration(self: *Emitter, w: *Io.Writer, at: i64, dur: i64) Error!void {
        return self.pacerPosition(w, self.mapper.durationTicks(at, dur));
    }

    /// A PACER tick, printed — beats and bars, or the fallback's
    /// seconds, whichever mode `mapper` is in.
    fn pacerPosition(self: *Emitter, w: *Io.Writer, tick: i64) Error!void {
        self.mapper.spell(w, tick) catch return error.OutOfMemory;
    }

    // ---- spans and small joins ----

    fn meterSpan(self: *const Emitter, i: usize) Diag.Span {
        if (i < self.doc.meter.len) return self.doc.meter[i].span;
        return .{ .start = 0, .end = 0 };
    }

    fn tempoSpan(self: *const Emitter, i: usize) Diag.Span {
        if (i < self.doc.tempo.len) return self.doc.tempo[i].span;
        return .{ .start = 0, .end = 0 };
    }

    fn hasSection(self: *const Emitter, name: []const u8) bool {
        for (self.derived.sections) |s| {
            if (std.mem.eql(u8, s.name, name)) return true;
        }
        return false;
    }
};

/// A tempo, printed as the shortest decimal that reads back as itself.
/// `spellBpm` takes the QUARTER rate and applies `d / 4`; the table
/// already holds pacer's own number, so `[n 4]` is what hands it
/// through untouched.
fn bpmText(w: *Io.Writer, bpm: f64) Error!void {
    pos.spellBpm(w, bpm, 4) catch return error.OutOfMemory;
}

/// A key's `:value`: a scalar, or a `[a b c]` vector of its live
/// components.
fn value(w: *Io.Writer, key: simplify.Key) Error!void {
    if (key.ncomp <= 1) return pr(w, "{d}", .{key.value[0]});
    w.writeByte('[') catch return error.OutOfMemory;
    var c: usize = 0;
    while (c < key.ncomp) : (c += 1) {
        if (c != 0) w.writeByte(' ') catch return error.OutOfMemory;
        try pr(w, "{d}", .{key.value[c]});
    }
    w.writeByte(']') catch return error.OutOfMemory;
}

/// The position map as JSON, what `export-score --map` writes beside a
/// score and what the landing fixtures carry: `{"entries":[…]}` with
/// `text` a `[start, end]` span into the emitted text and `doc` an array
/// of spans into the document text. No trailing newline; a file writer
/// adds one.
pub fn mapJson(w: *Io.Writer, map: []const MapEntry) Error!void {
    try pr(w, "{{\"entries\":", .{});
    try mapEntriesJson(w, map);
    try pr(w, "}}", .{});
}

/// `mapJson`'s array alone, for a caller that wraps it with facts of its
/// own (the fixtures' case name and document text).
pub fn mapEntriesJson(w: *Io.Writer, map: []const MapEntry) Error!void {
    w.writeByte('[') catch return error.OutOfMemory;
    for (map, 0..) |e, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        try pr(w, "{{\"text\":[{d},{d}],\"doc\":[", .{ e.text.start, e.text.end });
        for (e.doc, 0..) |d, j| {
            if (j != 0) w.writeByte(',') catch return error.OutOfMemory;
            try pr(w, "[{d},{d}]", .{ d.start, d.end });
        }
        try pr(w, "]}}", .{});
    }
    w.writeByte(']') catch return error.OutOfMemory;
}

/// The companion as JSON, what `export-score --origins` writes beside a
/// score: `{"version":1,"writes":[…],"origins":[…]}`. A write's `entry`
/// indexes the position map the same invocation writes; a contribution
/// carries its span, its role as a word, the edge on the four relation
/// roles, and (when it has one) an `origin` object — `placement`, and
/// `binding` when it is a binding or a `(place …)`'s content, with
/// `child` and `repeat` for content; or `clip`, `child`, `repeat` for a
/// legacy clip's. An origin record names its lane, its kind, its outside
/// rule (`null` for a `since`, which has no window), and each end's tick,
/// edge, relation token spans and declaration span. No trailing newline; a
/// file writer adds one.
pub fn originsJson(w: *Io.Writer, comp: *const Origins) Error!void {
    try pr(w, "{{\"version\":1,\"writes\":[", .{});
    for (comp.writes, 0..) |wr, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        try pr(w, "{{\"entry\":{d},\"contributions\":[", .{wr.entry});
        for (wr.contributions, 0..) |c, j| {
            if (j != 0) w.writeByte(',') catch return error.OutOfMemory;
            try pr(w, "{{\"span\":[{d},{d}],\"role\":\"{s}\"", .{
                c.span.start,
                c.span.end,
                @tagName(c.role),
            });
            if (c.edge) |e| try pr(w, ",\"edge\":\"{s}\"", .{e.head()});
            try contributionOriginJson(w, c);
            w.writeByte('}') catch return error.OutOfMemory;
        }
        try pr(w, "]}}", .{});
    }
    try pr(w, "],\"origins\":[", .{});
    for (comp.origins, 0..) |o, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        // Only a `progress` has a window, so only one has an outside rule:
        // a `since` says `null`, as the document said nothing.
        try pr(w, "{{\"lane\":{d},\"kind\":\"{s}\",\"outside\":", .{
            o.lane,
            @tagName(o.kind),
        });
        if (o.kind == .progress) {
            try pr(w, "\"{s}\"", .{@tagName(o.outside)});
        } else {
            try pr(w, "null", .{});
        }
        try pr(w, ",\"from\":", .{});
        try landmarkJson(w, o.from);
        try pr(w, ",\"until\":", .{});
        if (o.until) |u| try landmarkJson(w, u) else try pr(w, "null", .{});
        w.writeByte('}') catch return error.OutOfMemory;
    }
    try pr(w, "]}}", .{});
}

/// A contribution's four optional facts, as its `origin` object.
///
/// "No binding" does not by itself make a clip: a placement's own form
/// carries its index and no binding, exactly as a legacy clip's content
/// carries the clip's index and no binding. The two roles that NAME a
/// placement are what tell them apart.
fn contributionOriginJson(w: *Io.Writer, c: Contribution) Error!void {
    const place = c.place orelse return;
    const names_placement = c.bind != null or c.role == .placement or c.role == .binding;
    if (names_placement) {
        if (c.bind) |bind| {
            try pr(w, ",\"origin\":{{\"placement\":{d},\"binding\":{d}", .{ place, bind });
        } else {
            try pr(w, ",\"origin\":{{\"placement\":{d}", .{place});
        }
    } else {
        try pr(w, ",\"origin\":{{\"clip\":{d}", .{place});
    }
    if (c.child) |child| try pr(w, ",\"child\":{d}", .{child});
    if (c.repeat) |repeat| try pr(w, ",\"repeat\":{d}", .{repeat});
    w.writeByte('}') catch return error.OutOfMemory;
}

/// One origin end: where it landed, its edge, the relation's three spans
/// (offset omitted when none was written) and the landmark's declaration.
fn landmarkJson(w: *Io.Writer, lm: Landmark) Error!void {
    try pr(w, "{{\"tick\":{d},\"edge\":\"{s}\",\"form\":[{d},{d}]," ++
        "\"target\":[{d},{d}]", .{
        lm.tick,
        lm.edge.head(),
        lm.form.start,
        lm.form.end,
        lm.target.start,
        lm.target.end,
    });
    if (lm.offset.end > lm.offset.start) {
        try pr(w, ",\"offset\":[{d},{d}]", .{ lm.offset.start, lm.offset.end });
    }
    try pr(w, ",\"declaration\":[{d},{d}]}}", .{ lm.declaration.start, lm.declaration.end });
}

/// `Io.Writer.print` against an allocating sink: the only way it fails
/// is the allocator's way, and this module's error set says so.
fn pr(w: *Io.Writer, comptime fmt: []const u8, args: anytype) Error!void {
    w.print(fmt, args) catch return error.OutOfMemory;
}

// ---- tests ----
//
// `test_support` is imported HERE and not beside the other imports: the
// exporter consumes a `Doc` and a `Derived`, and the fixtures that build
// those out of a `Sequence` / a `Module` are the tests' business alone.

const support = @import("test_support.zig");

const q = Grid.TPQ;
const bar = 4 * Grid.TPQ;

test "score.exportScore: the native golden — plan 08's shape, line for line" {
    const gpa = testing.allocator;
    var fx = try support.native(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{ .source_name = "native.sjon" });
    defer out.deinit();

    try testing.expectEqualStrings(
        \\; exported from native.sjon (conductor: none, 4 lanes, 2 sections) by tempura 0.2.0
        \\; positions: 0 rounded (max 0b), durations: 0 rounded (max 0b); onsets: 1 aggregated
        \\(transport :bpm 125 :meter [4 4] :dur 4bar :end loop)
        \\; cue "the drop" — bar 2
        \\(scene :name intro :at 0bar :dur 2bar)
        \\(scene :name drop  :at 2bar :dur 2bar)
        \\(trigger :target kick :at [0bar 1b 2bar 8.5b 3bar 12.5b])
        \\(track :target glow
        \\  (key :at 0bar :value 0.2 :ease hold)
        \\  (key :at 1bar :value 0.9 :ease in-cubic)
        \\  (key :at 2bar :value 0.1 :ease (spring :damping 0.5)))
        \\(track :target hats :pattern (euclid 3 8 1))
        \\(track :target pulse :expr (* beat 2))
        \\(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)
        \\(target :name kick :arity 4)
        \\(target :name kick-vel :arity 1)
        \\(target :name glow :arity 1)
        \\(target :name hats :arity 1)
        \\(target :name pulse :arity 1)
        \\(target :name glow-amt :arity 1)
        \\
    , out.text);
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    try testing.expectEqual(@as(u32, 1), out.aggregated);
    try testing.expectEqual(@as(u32, 0), out.counter.rounded);
}

/// The Tide cut written with relations: `docs/plans/tide/proposed.sjon`'s
/// sections, cues and curve lanes, its formula lanes with the literal
/// expressions of `absolute/baseline.sjon` (a relation inside an `:expr`
/// is pacer's expression and not a position), and its one phrase placed
/// by a clip on a landmark, where the design doc has a `(place …)`.
const tide_relations: [:0]const u8 =
    \\(timeline :title "Tide" :length 52b :end hold)
    \\(tempo-point :at 0q :qpm 120)
    \\(tempo-point :at 16q :qpm 166)
    \\(meter-point :at 0q :sig [4 4])
    \\(cue :id call :name "First call" :at 8b)
    \\(cue :id accent :name "Drum accent" :at 24b)
    \\(section :name wide :at 0b :until (start close))
    \\(section :name close :at 16b :until (start chorus))
    \\(section :name chorus :at 24b :until 52b)
    \\(lane :name shot :kind curve :target stageLook
    \\  (keyframe :at 0b :value 0 :ease hold)
    \\  (keyframe :at (start chorus) :value 1 :ease hold))
    \\(lane :name call-time :kind formula :target callAge :expr (- beat 8))
    \\(lane :name hit-time :kind formula :target hitAge :expr (- beat 24))
    \\(lane :name sea-time :kind formula :target seaBeat :expr (+ 17 (- beat 16)))
    \\(lane :name zoom :kind curve :target zoom
    \\  (keyframe :at (start close) :value 1)
    \\  (keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))
    \\(lane :name release-view :kind curve :target pullback
    \\  (keyframe :at (start chorus) :value 0)
    \\  (keyframe :at (start chorus 4b) :value 1 :ease in-out-sine))
    \\(lane :name pattern-change :kind curve :target formation
    \\  (keyframe :at 0b :value 0 :ease hold)
    \\  (keyframe :at (start chorus 6.5b) :value 1 :ease hold)
    \\  (keyframe :at (start chorus 14.5b) :value 2 :ease hold))
    \\(phrase :name jump :length 8b
    \\  (lane :name launch :kind notes
    \\    (note :at 0b :dur 0.25b :key 60 :vel 100))
    \\  (lane :name return-home :kind curve
    \\    (keyframe :at 0b :value 0 :ease hold)
    \\    (keyframe :at 5b :value 0 :ease hold)
    \\    (keyframe :at 7b :value 1 :ease in-out-cubic)))
    \\(lane :name idle :kind curve :target jumpPacket
    \\  (keyframe :at 0b :value [0 -1 0 -1] :ease hold))
    \\(lane :name launch :kind notes :target jumpPacket
    \\  (clip :phrase jump :at (start chorus -1b) :repeat 3))
    \\(lane :name return-home :kind curve :target recall
    \\  (clip :phrase jump :at (start chorus -1b) :repeat 3))
    \\(lane :name rest :kind curve :target calm
    \\  (keyframe :at (end chorus -4b) :value 0)
    \\  (keyframe :at (end chorus -1b) :value 1 :ease in-out-sine))
;

/// One of the Tide plan's own documents — the literal twin the relation
/// document above has to export exactly like.
fn readTide(gpa: Allocator, name: []const u8) ![:0]u8 {
    const repo_root = @import("build_options").repo_root;
    const path = try std.fs.path.join(
        gpa,
        &.{ repo_root, "docs", "plans", "tide", "absolute", name },
    );
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1024 * 1024));
    defer gpa.free(bytes);
    return gpa.dupeZ(u8, bytes);
}

/// The first diagnostic of `code` in a result, or null. The exporter's
/// report also carries its own warnings, so a test asks by code.
fn diagOf(out: *const Result, code: Diag.Code) ?Diag.Diagnostic {
    for (out.diags.items()) |d| {
        if (d.code == code) return d;
    }
    return null;
}

/// A file under the repository root, NUL-terminated — the Tide corpus
/// document and the expected score the equivalence test reads.
fn readRepo(gpa: Allocator, rel: []const u8) ![:0]u8 {
    const repo_root = @import("build_options").repo_root;
    const path = try std.fs.path.join(gpa, &.{ repo_root, rel });
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(8 << 20));
    defer gpa.free(bytes);
    return gpa.dupeZ(u8, bytes);
}

/// A score from its `(transport …)` on — the two comments above it name
/// the source file — with the cue comments left out of both.
fn fromTransport(gpa: Allocator, text: []const u8) ![]u8 {
    const start = std.mem.indexOf(u8, text, "(transport ").?;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = text[start..];
    while (std.mem.indexOfScalar(u8, rest, '\n')) |eol| {
        const line = rest[0..eol];
        if (!std.mem.startsWith(u8, line, "; cue ")) {
            try out.appendSlice(gpa, line);
            try out.append(gpa, '\n');
        }
        rest = rest[eol + 1 ..];
    }
    return out.toOwnedSlice(gpa);
}

test "score.exportScore: the Tide cut written with relations exports the score its literal twin does" {
    const gpa = testing.allocator;
    const source = try readTide(gpa, "baseline.sjon");
    defer gpa.free(source);
    var literal = try support.fromText(gpa, source);
    defer literal.deinit();
    var related = try support.fromText(gpa, tide_relations);
    defer related.deinit();

    var a = try exportScore(gpa, &literal.doc, &literal.derived, &.{}, .{});
    defer a.deinit();
    var b = try exportScore(gpa, &related.doc, &related.derived, &.{}, .{});
    defer b.deinit();
    try testing.expectEqual(@as(usize, 0), b.diags.items().len);

    // The same score, form for form: every position a relation landed on
    // is the position the literal document wrote — a window's edges, a
    // keyframe's `:at`, and the clip that places the phrase.
    const want = try fromTransport(gpa, a.text);
    defer gpa.free(want);
    const got = try fromTransport(gpa, b.text);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);

    // The cue comments differ by exactly what the document gained: each
    // cue's `:id`, which is the landmark an `(at-cue …)` names.
    try testing.expect(std.mem.indexOf(u8, a.text, "; cue \"Drum accent\" — bar 6\n") != null);
    try testing.expect(std.mem.indexOf(u8, b.text, "; cue call \"First call\" — bar 2\n") != null);
    try testing.expect(std.mem.indexOf(
        u8,
        b.text,
        "; cue accent \"Drum accent\" — bar 6\n",
    ) != null);
}

/// The Tide cut written with slice 2's origins: the same sections and
/// cues as `corpus/relations-tide/doc.sjon`, with every formula lane
/// naming a landmark instead of pasting a literal expression.
const origins_doc: [:0]const u8 =
    \\(timeline :title "Tide" :length 52b :end hold)
    \\(tempo-point :at 0q :qpm 120)
    \\(tempo-point :at 16q :qpm 166)
    \\(meter-point :at 0q :sig [4 4])
    \\(cue :id call :name "First call" :at 8b)
    \\(cue :id accent :name "Drum accent" :at 24b)
    \\(section :name close :at 16b :until (start chorus))
    \\(section :name chorus :at 24b :until 52b)
    \\(lane :name call-time :kind formula :target callAge :expr (since (at-cue call)))
    \\(lane :name hit-time :kind formula :target hitAge :expr (since (at-cue accent)))
    \\(lane :name accent-time :kind formula :target accentAge
    \\  :expr (since (at-cue accent 0.25b)))
    \\(lane :name sea-time :kind formula :target seaBeat :expr (+ 17 (since (start close))))
    \\(lane :name push :kind formula :target pushAmt
    \\  :expr (progress (start close) (end close) :outside clamp))
    \\(lane :name water :kind formula :target waterAmt
    \\  :expr (progress (start close) (end close) :outside extend))
;

test "score.exportScore: origins lower to pacer expressions, byte for byte" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, origins_doc);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    for ([_][]const u8{
        "(track :target callAge :expr (- beat 8))",
        "(track :target hitAge :expr (- beat 24))",
        "(track :target accentAge :expr (- beat 24.25))",
        "(track :target seaBeat :expr (+ 17 (- beat 16)))",
        "(track :target pushAmt :expr (clamp (/ (- beat 16) 8) 0 1))",
        "(track :target waterAmt :expr (/ (- beat 16) 8))",
    }) |line| try testing.expect(std.mem.indexOf(u8, out.text, line) != null);

    // Every origin landed on the lattice and the lowering is the division
    // itself, so no position was rounded.
    try testing.expectEqual(@as(u32, 0), out.counter.rounded);
}

test "score.exportScore: an off-beat origin lowers to the exact quotient, and is 0 there" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 32b :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(section :name close :at 16b :dur 8b)
        \\(lane :name odd :kind formula :target odd :expr (since (start close 256t)))
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    // One PACER tick past 16b. The text is the shortest fixed decimal of
    // pacer's own quotient, so `(- beat N)` is exactly 0 at that tick.
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(track :target odd :expr (- beat 16.00000555000555))",
    ) != null);
    const n: f64 = 16.00000555000555;
    const tick = @as(f64, @floatFromInt(16 * 180_180 + 1));
    try testing.expectEqual(tick / 180_180.0, n);
}

test "score.exportScore: [6 8]'s beat is pacer's beat, so an origin lowers unrounded" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 12b :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [6 8])
        \\(section :name close :at 3b :dur 3b)
        \\(lane :name odd :kind formula :target odd :expr (since (start close)))
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(track :target odd :expr (- beat 3))",
    ) != null);
}

test "score.exportScore: a meter change keeps the beat when only the count moves" {
    const gpa = testing.allocator;
    // `[4 4]` to `[3 4]`: a pacer beat is still a quarter, so the
    // lowering is exact and the lane is emitted.
    var fx = try support.fromText(gpa,
        \\(timeline :length 16bar :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(meter-point :at 4bar :sig [3 4])
        \\(section :name close :at 8b :dur 2b)
        \\(lane :name odd :kind formula :target odd :expr (since (start close)))
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.count(.origin_unsupported));
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(track :target odd :expr (- beat 8))",
    ) != null);
}

test "score.exportScore: origin_unsupported — a meter whose beat changes length" {
    const gpa = testing.allocator;
    // `[4 4]` to `[7 8]`: an eighth is pacer's beat from bar 4, so a
    // musical origin has no exact lowering anywhere in the score.
    const source: [:0]const u8 =
        \\(timeline :length 16bar :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(meter-point :at 4bar :sig [7 8])
        \\(section :name close :at 8b :dur 2b)
        \\(lane :name odd :kind formula :target odd :expr (since (start close)))
    ;
    var fx = try support.fromText(gpa, source);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 1), out.diags.count(.origin_unsupported));
    try testing.expectEqual(@as(usize, 1), out.diags.count(.export_meter_unsupported));
    const diag = diagOf(&out, .origin_unsupported).?;
    try testing.expectEqual(Diag.Severity.err, diag.severity);
    try testing.expectEqualStrings(
        "the meter's beat changes length at bar 4 (4 to 8); pacer keeps one, so a musical " ++
            "origin has no exact lowering here",
        diag.message,
    );
    try testing.expectEqualStrings("(since (start close))", source[
        diag.span.start..diag.span.end
    ]);
    // The lane is not emitted: an unlowered form would make pacer refuse
    // the whole score.
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target odd") == null);
}

test "score.exportScore: origin_unsupported — the seconds fallback is not a musical beat" {
    const gpa = testing.allocator;
    // 600 tempo segments a whole bpm apart fall past pacer's 512, so the
    // score prints seconds; `beat` is then the transport's own, not the
    // document's.
    var fx = try ramped(gpa, 600, 1);
    defer fx.deinit();
    const arena = fx.doc.arena.allocator();
    const list = try arena.alloc(doc.Origin, 1);
    list[0] = .{
        .kind = .since,
        .span = .{ .start = 5, .end = 30 },
        .from = .{
            .edge = .start,
            .target = "close",
            .offset = null,
            .span = .{ .start = 0, .end = 0 },
            .target_span = .{ .start = 0, .end = 0 },
            .offset_span = .{ .start = 0, .end = 0 },
        },
        .from_tick = Grid.TPQ,
    };
    fx.doc.lanes[0].kind = .formula;
    fx.doc.lanes[0].notes = &.{};
    fx.doc.lanes[0].expr_src = "(since (start close))";
    fx.doc.lanes[0].origins = list;
    try reDerive(&fx);

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expect(out.seconds_mode);
    try testing.expectEqual(@as(usize, 1), out.diags.count(.origin_unsupported));
    const diag = diagOf(&out, .origin_unsupported).?;
    try testing.expectEqualStrings(
        "this score's positions ride pacer's seconds fallback, where beat is not a musical beat",
        diag.message,
    );
    try testing.expectEqual(@as(u32, 5), diag.span.start);
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target hit :expr") == null);
}

test "score.exportScore: a progress whose ends quantize onto one pacer tick is origin_span" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 32b :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(section :name close :at 16b :dur 8b)
        \\(lane :name push :kind formula :target pushAmt
        \\  :expr (progress (start close) (start close 1t) :outside clamp))
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    // The window opens on the grid (one tempura tick apart), so the load
    // kept it; on pacer's lattice both ends are one tick.
    try testing.expectEqual(@as(usize, 1), out.diags.count(.origin_span));
    try testing.expectEqualStrings(
        "progress needs a window that opens before it closes",
        out.diags.items()[0].message,
    );
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target pushAmt") == null);
}

test "score.exportScore: an origin track is a ROOT writer, never inside a scene" {
    // A formula track writes on every sample from 0; a scene carries a
    // window. The lowered track therefore sits at the root (column 0),
    // and it is exactly the `(scene …)` forms that carry windows.
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, origins_doc);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "\n(track :target pushAmt :expr (clamp (/ (- beat 16) 8) 0 1))\n",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(scene :name close  :at 4bar :dur 2bar)\n",
    ) != null);

    var lines = std.mem.splitScalar(u8, out.text, '\n');
    while (lines.next()) |line| {
        // A scene line is a window and nothing else; no form that carries
        // an expression may be nested in one.
        if (!std.mem.startsWith(u8, line, "(scene ")) continue;
        try testing.expect(std.mem.indexOf(u8, line, ":expr") == null);
        try testing.expect(std.mem.indexOf(u8, line, ":dur") != null);
    }
}

test "score.exportScore: a formula lane whose origins were all refused is not emitted" {
    // The loader drops a malformed or dangling origin but keeps the
    // expression's text; the exporter must not hand pacer a `(since …)`
    // it cannot read. The load's own diagnostic was the explanation.
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 4bar :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(section :name close :at 2b :dur 1b)
        \\(lane :name broken :kind formula :target broken :expr (since (start close)))
    );
    defer fx.deinit();
    // What a load that dropped the origin leaves: the text, no origin,
    // and the lane saying a form was dropped — the flag the exporter goes
    // by, since it reads no text of its own.
    fx.doc.lanes[0].expr_src = "(since (start nowhere))";
    fx.doc.lanes[0].origins = &.{};
    fx.doc.lanes[0].origins_dropped = true;

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target broken") == null);
}

test "score.exportScore: the corpus Tide cut with origins exports the literal twin's score" {
    // The brief's equivalence: `corpus/relations-tide/doc.sjon` with its
    // three formula lanes rewritten as origins must export what
    // `absolute/baseline.sjon` exports — the expected score, cue comments
    // aside. This is the whole slice end to end: read, land, lower.
    const gpa = testing.allocator;
    const corpus = try readRepo(gpa, "corpus/relations-tide/doc.sjon");
    defer gpa.free(corpus);
    var text: []u8 = try gpa.dupe(u8, corpus);
    const rewrites = [_][2][]const u8{
        .{ ":expr (- beat 8)", ":expr (since (at-cue call))" },
        .{ ":expr (- beat 24)", ":expr (since (at-cue accent))" },
        .{ ":expr (+ 17 (- beat 16))", ":expr (+ 17 (since (start close)))" },
    };
    for (rewrites) |pair| {
        const next = try std.mem.replaceOwned(u8, gpa, text, pair[0], pair[1]);
        gpa.free(text);
        text = next;
    }
    defer gpa.free(text);
    const source = try gpa.dupeZ(u8, text);
    defer gpa.free(source);

    var fx = try support.fromText(gpa, source);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    const expected = try readRepo(gpa, "docs/plans/tide/expected/baseline.score.sjon");
    defer gpa.free(expected);
    const want = try fromTransport(gpa, expected);
    defer gpa.free(want);
    const got = try fromTransport(gpa, out.text);
    defer gpa.free(got);
    try testing.expectEqualStrings(want, got);
}

test "score.exportScore: a formula lane with no origin takes the old path unchanged" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 4bar :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(lane :name pulse :kind formula :target pulse :expr (sin beat))
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(track :target pulse :expr (sin beat))",
    ) != null);
}


fn expectBound(
    out: *const Result,
    src: []const u8,
    text_slice: []const u8,
    doc_slice: []const u8,
) !void {
    for (out.map) |e| {
        if (!std.mem.eql(u8, out.text[e.text.start..e.text.end], text_slice)) continue;
        for (e.doc) |d| {
            if (std.mem.eql(u8, src[d.start..d.end], doc_slice)) return;
        }
    }
    return error.BindingMissing;
}

test "score.exportScore: the position map binds every emitted token to its document node" {
    const gpa = testing.allocator;
    var fx = try support.native(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{ .source_name = "native.sjon" });
    defer out.deinit();

    const src = support.native_source;
    // Every record is a span in the emitted text and one or more spans in
    // the document, both whole and inside their texts.
    try testing.expect(out.map.len > 0);
    for (out.map) |e| {
        try testing.expect(e.text.start < e.text.end);
        try testing.expect(e.text.end <= out.text.len);
        try testing.expect(e.doc.len > 0);
        for (e.doc) |d| {
            try testing.expect(d.start < d.end);
            try testing.expect(d.end <= src.len);
        }
    }

    // The transport's four points, each at its own document node: the
    // authored literal for `:dur` and `:end`, the point's whole form for
    // the tempo and the meter (a `Doc` keeps the form's span there).
    try expectBound(&out, src, "125", "(tempo-point :at 0q   :qpm 125)");
    try expectBound(&out, src, "[4 4]", "(meter-point :at 0bar :sig [4 4])");
    try expectBound(&out, src, "4bar", "4bar");
    try expectBound(&out, src, "loop", "loop");

    // A scene's `:at` and `:dur` bind the section's own node.
    try expectBound(&out, src, "0bar", "(section :name intro :at 0bar :dur 2bar)");
    try expectBound(&out, src, "2bar", "(section :name drop  :at 2bar :dur 2bar)");

    // The chord at 0q: one emitted token, two document notes, and BOTH
    // identities are named. The claim is the binding, so the check is
    // the two notes themselves and not the shape of two `(note ` spans.
    var chord = false;
    for (out.map) |e| {
        if (!std.mem.eql(u8, out.text[e.text.start..e.text.end], "0bar")) continue;
        if (e.doc.len != 2) continue;
        var key_36 = false;
        var key_43 = false;
        for (e.doc) |d| {
            const node = src[d.start..d.end];
            if (std.mem.eql(u8, node, "(note :at 0q   :dur 0.5q :key 36 :vel 110)")) key_36 = true;
            if (std.mem.eql(u8, node, "(note :at 0q   :dur 0.5q :key 43 :vel 96)")) key_43 = true;
        }
        if (key_36 and key_43) chord = true;
    }
    try testing.expect(chord);

    // A clip-placed onset binds the phrase's note, wherever the repeat
    // put it, and the native keyframes bind their own forms.
    try expectBound(&out, src, "8.5b", "(note :at 0.5q :dur 0.25q :key 38 :vel 80)");
    try expectBound(&out, src, "1bar", "(keyframe :at 4q :value 0.9 :ease in-cubic)");
    try expectBound(
        &out,
        src,
        "2bar",
        "(keyframe :at 8q :value 0.1 :ease (spring :damping 0.5))",
    );

    // A cue is a comment: the record points at the comment's bytes and at
    // the cue node the comment came from.
    try expectBound(&out, src, "; cue \"the drop\" — bar 2", "(cue :name \"the drop\" :at 2bar)");

    // A pass-through root maps to itself, 1:1, form bytes only.
    try expectBound(
        &out,
        src,
        "(target :name kick :arity 4)",
        "(target :name kick :arity 4)",
    );
    try expectBound(
        &out,
        src,
        "(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)",
        "(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)",
    );
}

test "score.exportScore: a coalesced tempo run names every point that merged into it" {
    const gpa = testing.allocator;
    var fx = try synthetic(gpa, &.{
        .{ .tick = 0, .tempo = .{ .qpm = 120 }, .span = .{ .start = 10, .end = 11 } },
        .{ .tick = q, .tempo = .{ .qpm = 120 }, .span = .{ .start = 20, .end = 21 } },
        .{ .tick = 2 * q, .tempo = .{ .qpm = 140 }, .span = .{ .start = 30, .end = 31 } },
    }, &.{.{ .tick = 0, .n = 4, .d = 4, .span = .{ .start = 40, .end = 41 } }}, 4 * q);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    // The transport's `:bpm` ran over the two equal points.
    var transport = false;
    for (out.map) |e| {
        if (!std.mem.eql(u8, out.text[e.text.start..e.text.end], "120")) continue;
        try testing.expectEqual(@as(usize, 2), e.doc.len);
        try testing.expectEqual(@as(u32, 10), e.doc[0].start);
        try testing.expectEqual(@as(u32, 20), e.doc[1].start);
        transport = true;
    }
    try testing.expect(transport);

    // The `(tempo :at 2b :bpm 140)` form came from the third point alone
    // (the trigger's own `2b` element is a different record on the same
    // text slice).
    var form = false;
    for (out.map) |e| {
        if (!std.mem.eql(u8, out.text[e.text.start..e.text.end], "2b")) continue;
        if (e.doc[0].start != 30) continue;
        try testing.expectEqual(@as(usize, 1), e.doc.len);
        form = true;
    }
    try testing.expect(form);
}

test "score.exportScore: a --velocity key carries the same merged onset set as its trigger" {
    const gpa = testing.allocator;
    var fx = try support.native(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{
        .source_name = "native.sjon",
        .velocity = true,
    });
    defer out.deinit();

    // The chord's tick is printed twice: once in the trigger, once in
    // the `-vel` key, and both records carry both notes.
    var merged: usize = 0;
    for (out.map) |e| {
        if (!std.mem.eql(u8, out.text[e.text.start..e.text.end], "0bar")) continue;
        if (e.doc.len != 2) continue;
        try testing.expect(
            std.mem.startsWith(u8, support.native_source[e.doc[0].start..e.doc[0].end], "(note "),
        );
        merged += 1;
    }
    try testing.expectEqual(@as(usize, 2), merged);
}

test "score.exportScore: a lane bound at a channel SET reads every channel into one trigger" {
    // What a dump writes for a lane rendered on two channels and edited
    // on one (`residue/reconcile.zig`, `bindLane`): `:ch [1 2]`. Both
    // channels' notes reach `derive`'s onsets — each with its own
    // channel — and both reach the score, on the one lane.
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 1bar :conductor song)
        \\
        \\(anchor :id song :kind smf :file "kit.mid")
        \\(midi/smf :format 1 :division 96)
        \\(midi/mtrk
        \\  (set-tempo :at 0 :us 500000)
        \\  (time-signature :at 0 :num 4 :denom 4 :clocks 24 :thirty-seconds 8)
        \\  (end-of-track :at 384))
        \\(midi/mtrk
        \\  (note-on :at 0 :ch 1 :key 36 :vel 100)
        \\  (note-off :at 96 :ch 1 :key 36 :vel 64)
        \\  (note-on :at 96 :ch 2 :key 38 :vel 80)
        \\  (note-off :at 192 :ch 2 :key 38 :vel 64)
        \\  (note-on :at 192 :ch 3 :key 42 :vel 70)
        \\  (note-off :at 288 :ch 3 :key 42 :vel 64)
        \\  (end-of-track :at 384))
        \\
        \\(lane :name kit :kind notes :from song :track 2 :ch [1 2])
        \\
    );
    defer fx.deinit();

    const onsets = fx.derived.lanes[0].onsets;
    try testing.expectEqual(@as(usize, 2), onsets.len);
    try testing.expectEqual(@as(u7, 36), onsets[0].key);
    try testing.expectEqual(@as(u4, 0), onsets[0].ch);
    try testing.expectEqual(@as(u7, 38), onsets[1].key);
    try testing.expectEqual(@as(u4, 1), onsets[1].ch);
    try testing.expectEqual(@as(i64, q), onsets[1].tick);

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{ .source_name = "kit.sjon" });
    defer out.deinit();
    // Two onsets, one trigger — and channel 3's note, outside the set,
    // is nobody's.
    try testing.expect(
        std.mem.indexOf(u8, out.text, "(trigger :target kit :at [0bar 1b])") != null,
    );
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.text, "(trigger "));
}

test "score.exportScore: --velocity writes a sibling -vel track with the loudest velocity" {
    const gpa = testing.allocator;
    var fx = try support.native(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{
        .source_name = "native.sjon",
        .velocity = true,
    });
    defer out.deinit();

    // The chord's loudest onset is 110; `110 / 127` is the first key.
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target kick-vel\n") != null);
    try testing.expect(
        std.mem.indexOf(u8, out.text, "(key :at 0bar :value 0.86614174 :ease hold)") != null,
    );
    // …and the quieter 96 of that same chord never appears.
    try testing.expect(std.mem.indexOf(u8, out.text, "0.7559055") == null);
    try testing.expect(
        std.mem.indexOf(u8, out.text, "(key :at 1b :value 0.503937 :ease hold)") != null,
    );
}

test "score.exportScore: an SMF-conducted document names its conductor and takes its tempo" {
    const gpa = testing.allocator;
    var fx = try support.smfConducted(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{ .source_name = "smf.sjon" });
    defer out.deinit();

    try testing.expectEqualStrings(
        \\; exported from smf.sjon (conductor: impulse.mid, 2 lanes, 0 sections) by tempura 0.2.0
        \\; positions: 0 rounded (max 0b), durations: 0 rounded (max 0b); onsets: 0 aggregated
        \\; curve keys: 5 → 5 within eps 0.007874016
        \\(transport :bpm 125 :meter [4 4] :dur 2bar :end hold)
        \\(tempo :at 1b :bpm 150)
        \\(trigger :target kick :at [0bar 0.5b])
        \\(track :target filter
        \\  (key :at 0bar :value 0 :ease hold)
        \\  (key :at 0.25b :value 0.2519685 :ease hold)
        \\  (key :at 0.5b :value 0.503937 :ease hold)
        \\  (key :at 0.75b :value 0.7559055 :ease hold)
        \\  (key :at 1b :value 1 :ease hold))
        \\(target :name kick :arity 4)
        \\(target :name kick-vel :arity 1)
        \\(target :name filter :arity 1)
        \\
    , out.text);
}

test "score.exportScore: an IT-conducted document's Txx rows become (tempo …) forms" {
    const gpa = testing.allocator;
    var fx = try support.itConducted(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{ .source_name = "it.sjon" });
    defer out.deinit();

    // The module's three segments — 125, 150 and 200 quarter notes per
    // minute at ticks 0, 1q and 2q — are pacer's bpm under `[4 4]`.
    try testing.expect(std.mem.indexOf(u8, out.text, "(conductor: impulse-04.it,") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, ":bpm 125 :meter [4 4]") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "(tempo :at 1b :bpm 150)\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "(tempo :at 2b :bpm 200)\n") != null);
    // …and the walk's own onsets are the bound lane's trigger: rows 0, 4,
    // 8 and 12 of a 16-row pattern at speed 6 are the four quarters.
    try testing.expect(
        std.mem.indexOf(u8, out.text, "(trigger :target bass :at [0bar 1b 2b 3b])\n") != null,
    );
}

test "score.exportScore: adjacent equal tempi coalesce into one segment" {
    const gpa = testing.allocator;
    var fx = try synthetic(gpa, &.{
        .{ .tick = 0, .tempo = .{ .qpm = 120 } },
        .{ .tick = q, .tempo = .{ .qpm = 120 } },
        .{ .tick = 2 * q, .tempo = .{ .qpm = 140 } },
        .{ .tick = 3 * q, .tempo = .{ .qpm = 140 } },
    }, &.{.{ .tick = 0, .n = 4, .d = 4 }}, bar);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.text, "(tempo :at"));
    try testing.expect(std.mem.indexOf(u8, out.text, "(tempo :at 2b :bpm 140)") != null);
}

test "score.exportScore: past 512 segments, tempo_eps coalesces — and failing that, seconds" {
    const gpa = testing.allocator;

    // 600 segments a thousandth of a bpm apart: under `tempo_eps` they
    // are one tempo, and the score keeps its beat positions.
    var near = try ramped(gpa, 600, 0.001);
    defer near.deinit();
    var coalesced = try exportScore(gpa, &near.doc, &near.derived, &.{}, .{});
    defer coalesced.deinit();
    try testing.expect(!coalesced.seconds_mode);
    try testing.expect(std.mem.count(u8, coalesced.text, "(tempo :at") <= 511);
    try testing.expectEqual(@as(usize, 0), coalesced.diags.count(.export_tempo_budget));

    // 600 segments a whole bpm apart: nothing coalesces, pacer's 512 is
    // out of reach, and the score falls back to `s` positions with a
    // warning (it 09's fallback).
    var wide = try ramped(gpa, 600, 1);
    defer wide.deinit();
    var seconds = try exportScore(gpa, &wide.doc, &wide.derived, &.{}, .{});
    defer seconds.deinit();
    try testing.expect(seconds.seconds_mode);
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, seconds.text, "(tempo :at"));
    try testing.expectEqual(@as(usize, 1), seconds.diags.count(.export_tempo_budget));
    try testing.expect(std.mem.indexOf(u8, seconds.text, "(trigger :target hit :at [0s ") != null);

    // Every `s` position floors back onto the tick the exporter claims,
    // through pacer's degenerate seconds path — the same property the
    // beat positions have, checked here in pacer's op order and through
    // the real `pacer.wasm` by the node landing proof.
    const tps = pos.ticksPerSecond(pos.pacerBpm(100, 4), 4);
    try testing.expectEqual(@as(usize, 1), seconds.landings.len);
    for (seconds.landings[0].ticks, 0..) |tick, i| {
        const text = try nthPosition(seconds.text, "(trigger :target hit :at [", i);
        try testing.expect(std.mem.endsWith(u8, text, "s"));
        const secs = try std.fmt.parseFloat(f64, text[0 .. text.len - 1]);
        try testing.expectEqual(tick, pos.pacerFloor(secs, tps));
    }
    // …and they are strictly ascending, which is what keeps pacer from
    // refusing the list (`trigger_invalid`).
    const ticks = seconds.landings[0].ticks;
    for (ticks[1..], ticks[0 .. ticks.len - 1]) |next, prev| try testing.expect(next > prev);
}

test "score.exportScore: in seconds mode a window whose end is past f64's clock spans forward" {
    // The chain, as it ran: a `:qpm` of 3.4e-301 is a tempo the map
    // accepts, and a few quarter notes after it the wall clock is +inf.
    // In the seconds fallback `nearest(+inf)` answered tick 0, so the
    // second scene — starting before the stall, ending after it —
    // spanned BACKWARDS and `spellSeconds` asserted on the negative
    // tick. An infinite clock now lands on the grid's ceiling, which is
    // at or after every finite one, so a span is never negative.
    const gpa = testing.allocator;
    var fx = try support.slideStalled(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expect(out.seconds_mode);
    try testing.expect(std.mem.indexOf(u8, out.text, "(scene :name two :at ") != null);
    // Every note past the stall lands on the ceiling, and none on zero.
    const hits = out.landings[0].ticks;
    try testing.expect(hits[hits.len - 1] == Grid.MAX_TICK);
    for (hits[1..]) |tick| try testing.expect(tick > 0);
}

test "score.exportScore: in seconds mode a scene's :dur is its OWN span, not the seconds from zero" {
    const gpa = testing.allocator;
    // The 512 fallback over a tempo that doubles at bar 1: a scene on
    // the second bar lasts half as long in seconds as one on the first,
    // and a `:dur` measured from tick 0 would print the first's.
    var fx = try support.slideConducted(gpa);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expect(out.seconds_mode);

    const one = try nthValue(out.text, "(scene :name one :at ", 1);
    const two = try nthValue(out.text, "(scene :name two :at ", 1);
    try testing.expect(!std.mem.eql(u8, one, two));
    // The second window is the shorter one: the piece is accelerating.
    const one_secs = try std.fmt.parseFloat(f64, one[0 .. one.len - 1]);
    const two_secs = try std.fmt.parseFloat(f64, two[0 .. two.len - 1]);
    try testing.expect(two_secs < one_secs);
    // And `:at` of the second scene is where the first one ends.
    const two_at = try nthValue(out.text, "(scene :name two :at ", 0);
    try testing.expectEqualStrings(one, two_at[0..two_at.len]);
}

test "score.exportScore: a meter pacer cannot carry falls back to [4 4] over quarters" {
    const gpa = testing.allocator;
    // `d = 32` is tempura's grid and past pacer's `meter-component` 16.
    var fx = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{.{ .tick = 0, .n = 5, .d = 32 }},
        4 * q,
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.export_meter_unsupported));
    try testing.expectEqual(Diag.Severity.warning, out.diags.items()[0].severity);
    try testing.expectEqual([2]u8{ 4, 4 }, out.meter);
    try testing.expect(std.mem.indexOf(u8, out.text, ":meter [4 4]") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "; warning: ") != null);
    // A quarter is one pacer beat under the fallback, so the positions
    // stay exact whatever the document's own meter was.
    try testing.expect(
        std.mem.indexOf(u8, out.text, "(trigger :target hit :at [0bar 1b 2b 3b])") != null,
    );
}

test "score.exportScore: a meter CHANGE keeps pacer's first meter and says so" {
    const gpa = testing.allocator;
    var fx = try synthetic(gpa, &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }}, &.{
        .{ .tick = 0, .n = 4, .d = 4 },
        .{ .tick = bar, .n = 3, .d = 4 },
    }, 2 * bar);
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.export_meter_unsupported));
    try testing.expect(
        std.mem.indexOf(u8, out.text, "; warning: meter changes to [3 4] at bar 1") != null,
    );
    try testing.expect(std.mem.indexOf(u8, out.text, ":meter [4 4]") != null);
}

test "score.exportScore: export_bpm_out_of_range — :qpm 600 in [12 8] is 1200 pacer bpm" {
    const gpa = testing.allocator;
    var fx = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 600 } }},
        &.{.{ .tick = 0, .n = 12, .d = 8 }},
        6 * q,
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.export_bpm_out_of_range));
    try testing.expect(out.diags.hasErrors());
    try testing.expect(std.mem.indexOf(u8, out.text, "; error: ") != null);
}

test "score.exportScore: qpm · d / 4 — a [6 8] document's eighth is pacer's beat" {
    const gpa = testing.allocator;
    var fx = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 125 } }},
        &.{.{ .tick = 0, .n = 6, .d = 8 }},
        3 * q,
    );
    defer fx.deinit();

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    // Twice the quarter rate, never half it: midi 05 wrote the factor
    // inverted and plan 08 pins the direction.
    try testing.expect(std.mem.indexOf(u8, out.text, "(transport :bpm 250 :meter [6 8]") != null);
    try testing.expectEqual(@as(usize, 0), out.diags.count(.export_bpm_out_of_range));
}

test "score.exportScore: scene_duplicate and passthrough_conducts are the door's own guard" {
    const gpa = testing.allocator;
    var fx = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{.{ .tick = 0, .n = 4, .d = 4 }},
        bar,
    );
    defer fx.deinit();

    const arena = fx.doc.arena.allocator();
    const sections = try arena.alloc(doc.Section, 1);
    sections[0] = .{ .name = "intro", .at = 0, .dur = bar, .span = .{ .start = 0, .end = 1 } };
    fx.doc.sections = sections;

    const through = try arena.alloc(doc.Passthrough, 3);
    through[0] = .{
        .head = "scene",
        .text = "(scene :name intro :at 0b :dur 4b)",
        .comments = &.{},
        .span = .{ .start = 0, .end = 1 },
    };
    through[1] = .{
        .head = "transport",
        .text = "(transport :bpm 90 :meter [4 4])",
        .comments = &.{},
        .span = .{ .start = 0, .end = 1 },
    };
    through[2] = .{
        .head = "target",
        .text = "(target :name hit :arity 4)",
        .comments = &.{},
        .span = .{ .start = 0, .end = 1 },
    };
    fx.doc.passthrough = through;
    try reDerive(&fx);

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.scene_duplicate));
    try testing.expectEqual(@as(usize, 1), out.diags.count(.passthrough_conducts));
    // Neither colliding root is printed: a score with two transports, or
    // two scenes of one name, is one pacer refuses outright.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.text, "(scene :name intro"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.text, "(transport :bpm"));
    // Everything else passes through, verbatim.
    try testing.expect(std.mem.indexOf(u8, out.text, "(target :name hit :arity 4)") != null);
}

test "score.exportScore: a pass-through root keeps its comments, above it, in order" {
    const gpa = testing.allocator;
    var fx = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{.{ .tick = 0, .n = 4, .d = 4 }},
        bar,
    );
    defer fx.deinit();

    const arena = fx.doc.arena.allocator();
    const comments = try arena.alloc([]const u8, 2);
    comments[0] = "; the knob the piece is played with";
    comments[1] = "; pinned, so it is text";
    const through = try arena.alloc(doc.Passthrough, 1);
    through[0] = .{
        .head = "control",
        .text = "(control :id amt :type slider :min 0 :max 1 :value 0.5)",
        .comments = comments,
        .span = .{ .start = 0, .end = 1 },
    };
    fx.doc.passthrough = through;

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expect(std.mem.indexOf(u8, out.text,
        \\; the knob the piece is played with
        \\; pinned, so it is text
        \\(control :id amt :type slider :min 0 :max 1 :value 0.5)
    ) != null);
}

test "score.exportScore: the two budget warnings, past 1 000 onsets and past max-keys-per-track" {
    const gpa = testing.allocator;

    var many = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{.{ .tick = 0, .n = 4, .d = 4 }},
        1024 * q,
    );
    defer many.deinit();
    try addNotes(&many, 1001);
    var onsets = try exportScore(gpa, &many.doc, &many.derived, &.{}, .{});
    defer onsets.deinit();
    try testing.expectEqual(@as(usize, 1), onsets.diags.count(.export_onset_budget));

    var keys = try synthetic(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{.{ .tick = 0, .n = 4, .d = 4 }},
        1024 * q,
    );
    defer keys.deinit();
    try addKeyframes(&keys, 600);
    var curve = try exportScore(gpa, &keys.doc, &keys.derived, &.{}, .{});
    defer curve.deinit();
    try testing.expectEqual(@as(usize, 1), curve.diags.count(.export_key_budget));
    // A native lane is never simplified, so every one of them is printed
    // and the warning is the only thing the budget does about it.
    try testing.expectEqual(@as(usize, 600), std.mem.count(u8, curve.text, "(key :at "));
}

// ---- test fixtures ----

/// A document whose time is its own, with one `hit` notes lane on the
/// quarters of its first bar — enough for every position in the score to
/// come from somewhere.
fn synthetic(
    gpa: std.mem.Allocator,
    tempo: []const TimeMap.TempoPoint,
    meter: []const TimeMap.MeterPoint,
    length: i64,
) !support.Fixture {
    var d: doc.Doc = .empty(gpa);
    errdefer d.deinit();
    const arena = d.arena.allocator();

    d.tempo = try arena.dupe(TimeMap.TempoPoint, tempo);
    d.meter = try arena.dupe(TimeMap.MeterPoint, meter);
    d.length = length;

    const notes = try arena.alloc(doc.Note, 4);
    for (notes, 0..) |*n, i| n.* = .{
        .at = @as(i64, @intCast(i)) * q,
        .dur = @divExact(q, 2),
        .key = 36,
        .vel = 100,
        .ch = 0,
        .off_vel = null,
        .span = .{ .start = 0, .end = 1 },
    };
    const lane_list = try arena.alloc(doc.Lane, 1);
    lane_list[0] = .{
        .name = "hit",
        .kind = .notes,
        .target = "hit",
        .range = null,
        .binding = null,
        .notes = notes,
        .keyframes = &.{},
        .clips = &.{},
        .query_src = null,
        .expr_src = null,
        .span = .{ .start = 0, .end = 1 },
    };
    d.lanes = lane_list;

    const derived = try derive.derive(gpa, &d);
    return .{ .doc = d, .derived = derived };
}

/// The `i`-th whitespace-separated token of the list that follows
/// `prefix` in `text`.
fn nthPosition(text: []const u8, prefix: []const u8, i: usize) ![]const u8 {
    const at = std.mem.indexOf(u8, text, prefix) orelse return error.PrefixNotFound;
    var rest = text[at + prefix.len ..];
    rest = rest[0 .. std.mem.indexOfScalar(u8, rest, ']') orelse rest.len];
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    var seen: usize = 0;
    while (it.next()) |tok| : (seen += 1) {
        if (seen == i) return tok;
    }
    return error.PositionNotFound;
}

/// The `i`-th whitespace-separated token after `prefix` on its line —
/// `nthValue(text, "(scene :name two :at ", 1)` is that scene's `:dur`
/// value, two tokens on (`:dur` itself is token 1... hence the `:dur `
/// skip below).
fn nthValue(text: []const u8, prefix: []const u8, i: usize) ![]const u8 {
    const at = std.mem.indexOf(u8, text, prefix) orelse return error.PrefixNotFound;
    var rest = text[at + prefix.len ..];
    rest = rest[0 .. std.mem.indexOfScalar(u8, rest, ')') orelse rest.len];
    var it = std.mem.tokenizeScalar(u8, rest, ' ');
    var seen: usize = 0;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, ":dur")) continue;
        if (seen == i) return tok;
        seen += 1;
    }
    return error.ValueNotFound;
}

/// `count` tempo segments, `step` bpm apart — the per-tick slide plan 08
/// names as the case the 512 budget exists for.
fn ramped(gpa: std.mem.Allocator, count: usize, step: f64) !support.Fixture {
    var points = std.ArrayList(TimeMap.TempoPoint).empty;
    defer points.deinit(gpa);
    for (0..count) |i| try points.append(gpa, .{
        .tick = @as(i64, @intCast(i)) * @divExact(q, 16),
        .tempo = .{ .qpm = 100 + @as(f64, @floatFromInt(i)) * step },
    });
    return synthetic(gpa, points.items, &.{.{ .tick = 0, .n = 4, .d = 4 }}, 1024 * q);
}

/// Replace the fixture's lane with `n` onsets, one per 32nd, and
/// re-derive.
fn addNotes(fx: *support.Fixture, n: usize) !void {
    const arena = fx.doc.arena.allocator();
    const notes = try arena.alloc(doc.Note, n);
    for (notes, 0..) |*note, i| note.* = .{
        .at = @as(i64, @intCast(i)) * @divExact(q, 4),
        .dur = @divExact(q, 8),
        .key = 36,
        .vel = 100,
        .ch = 0,
        .off_vel = null,
        .span = .{ .start = 0, .end = 1 },
    };
    fx.doc.lanes[0].notes = notes;
    try reDerive(fx);
}

/// Replace the fixture's lane with a native curve of `n` keyframes.
fn addKeyframes(fx: *support.Fixture, n: usize) !void {
    const arena = fx.doc.arena.allocator();
    const keys = try arena.alloc(doc.Keyframe, n);
    for (keys, 0..) |*key, i| key.* = .{
        .at = @as(i64, @intCast(i)) * @divExact(q, 4),
        .value = .{ @as(f32, @floatFromInt(i % 97)) / 97.0, 0, 0, 0 },
        .ncomp = 1,
        .ease_src = "linear",
        .span = .{ .start = 0, .end = 1 },
    };
    fx.doc.lanes[0].kind = .curve;
    fx.doc.lanes[0].notes = &.{};
    fx.doc.lanes[0].keyframes = keys;
    try reDerive(fx);
}

fn reDerive(fx: *support.Fixture) !void {
    const gpa = fx.derived.arena.child_allocator;
    fx.derived.deinit();
    fx.derived = try derive.derive(gpa, &fx.doc);
}

test "score.exportScore: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails with
    // error.OutOfMemory and testing.allocator sees no leak; past the last
    // index it succeeds. Bounded by the number of allocations the call
    // makes, which the loop discovers.
    const gpa = testing.allocator;
    var fx = try support.native(gpa);
    defer fx.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = exportScore(failing.allocator(), &fx.doc, &fx.derived, &.{}, .{});
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            var score = try result;
            score.deinit();
            break;
        }
    }
}

test "score.exportScore: export_zero_length preserves the document and names its length source" {
    const gpa = testing.allocator;
    inline for (.{ "(timeline)", "(timeline :length 0bar)" }) |header| {
        const source = "; an empty document is still valid\n" ++ header ++
            "\n(tempo-point :at 0q :qpm 60)\n(meter-point :at 0bar :sig [4 4])\n";
        var fx = try support.fromText(gpa, source);
        defer fx.deinit();
        try testing.expectEqual(@as(i64, 0), fx.derived.map.length);

        var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
        defer out.deinit();
        try testing.expectEqual(@as(usize, 1), out.diags.count(.export_zero_length));
        try testing.expect(out.diags.hasErrors());
        const diag = out.diags.items()[0];
        try testing.expectEqual(Diag.Severity.err, diag.severity);
        try testing.expectEqualStrings(
            if (fx.doc.length != null) "0bar" else header,
            source[diag.span.start..diag.span.end],
        );
        try testing.expectEqual(@as(i64, 0), fx.derived.map.length);
        try testing.expectEqual(@as(usize, 0), out.text.len);
        try testing.expectEqual(@as(usize, 0), out.landings.len);
    }
}

test "score.exportScore: the explicit one-bar identity exports without an error" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 1bar :end hold)
        \\(tempo-point :at 0q :qpm 60)
        \\(meter-point :at 0bar :sig [4 4])
    );
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "(transport :bpm 60 :meter [4 4] :dur 1bar :end hold)",
    ) != null);
}

// ---- tests: placements and events ----

const place_packet: [:0]const u8 =
    \\(timeline :length 16b :end hold)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0q :sig [4 4])
    \\(section :name chorus :at 8b :until 16b)
    \\(lane :name rest :kind curve :target calm
    \\  (keyframe :at 0b :value 0 :ease hold))
    \\(phrase :name jump :length 8b
    \\  (lane :name launch :kind events
    \\    (event :at 0b)
    \\    (event :at 4b))
    \\  (lane :name return-home :kind curve
    \\    (keyframe :at 0b :value 0 :ease hold)
    \\    (keyframe :at 7b :value 1 :ease in-out-cubic)))
    \\(place :phrase jump :at 4b :repeat 1
    \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
    \\  (bind :lane return-home :target recall))
    \\(lane :name tail :kind curve :target after
    \\  (keyframe :at 0b :value 0 :ease hold))
;

const place_age: [:0]const u8 =
    \\(timeline :length 16b :end hold)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0q :sig [4 4])
    \\(phrase :name jump :length 8b
    \\  (lane :name launch :kind events
    \\    (event :at 0b)
    \\    (event :at 4b)))
    \\(place :phrase jump :at 4b :repeat 1
    \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
    \\  (bind :lane launch :target jumpAge :output age :idle -1))
;

// The `(trigger …)`/idle pair an events placement must print, packet
// spelling: the idle writer first, then the trigger with NO `:output`.
test "score.exportScore: a packet events bind is an idle track then a plain trigger" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, place_packet);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    try testing.expect(std.mem.indexOf(u8, out.text,
        \\(track :target jumpPacket
        \\  (key :at 0bar :value [0 -1 0 -1] :ease hold))
        \\(trigger :target jumpPacket :at [1bar 2bar])
        \\
    ) != null);
    // The packet spelling is the pre-0.3.0 one: no `:output` anywhere.
    try testing.expect(std.mem.indexOf(u8, out.text, ":output") == null);
    try testing.expect(std.mem.indexOf(u8, out.text, "pacer 0.3.0") == null);
    try testing.expect(std.mem.indexOf(u8, out.text, "(track :target recall\n") != null);
}

test "score.exportScore: an age bind prints a scalar idle and :output age" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, place_age);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    try testing.expect(std.mem.indexOf(u8, out.text,
        \\  (key :at 0bar :value -1 :ease hold))
        \\(trigger :target jumpAge :at [1bar 2bar] :output age)
        \\
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "; needs pacer 0.3.0 or newer: a scalar :output age trigger has no earlier spelling\n",
    ) != null);
}

test "score.exportScore: a pickup before a scene is a root writer, never gated by it" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, place_packet);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    // The launch at 4b is before the chorus window at 8b, and it is a
    // form of its own at column 0 — not a child of the scene that opens
    // after it.
    const launcher = fx.derived.laneByName("jump.launch").?;
    try testing.expect(launcher.onsets[0].tick < fx.derived.sections[0].at);
    try testing.expect(std.mem.indexOf(
        u8,
        out.text,
        "\n(trigger :target jumpPacket :at [1bar 2bar])\n",
    ) != null);
    // Every scene is one line and carries no children: the only writers
    // with a window are the scenes themselves.
    var lines = std.mem.splitScalar(u8, out.text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "(scene ")) continue;
        try testing.expect(std.mem.endsWith(u8, line, ")"));
        const next = lines.peek() orelse break;
        try testing.expect(!std.mem.startsWith(u8, next, "  "));
    }
}

// An events lane with nothing on it: the idle track stands, the trigger
// is not emitted, and the bind says why.
test "score.exportScore: an empty event schedule emits the idle track and says so" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 16b :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events))
        \\(place :phrase jump :at 4b :repeat 1
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    );
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.event_schedule_empty));
    const d = diagOf(&out, .event_schedule_empty).?;
    try testing.expectEqual(Diag.Severity.warning, d.severity);
    try testing.expectEqual(fx.doc.places[0].binds[0].span, d.span);
    try testing.expect(std.mem.indexOf(u8, out.text,
        \\(track :target jumpPacket
        \\  (key :at 0bar :value [0 -1 0 -1] :ease hold))
        \\
    ) != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "(trigger :target jumpPacket") == null);
    try testing.expectEqual(@as(usize, 0), out.landings.len);
}

test "score.exportScore: two events on one pacer tick are one event_collision" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa,
        \\(timeline :length 16b :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events
        \\    (event :at 512t)
        \\    (event :at 570t)))
        \\(place :phrase jump :at 0b :repeat 1
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    );
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.event_collision));
    const d = diagOf(&out, .event_collision).?;
    try testing.expectEqual(Diag.Severity.warning, d.severity);
    try testing.expectEqual(fx.doc.places[0].binds[0].span, d.span);
    try testing.expect(std.mem.indexOf(u8, d.message, "merges 1 event(s)") != null);
    try testing.expect(std.mem.endsWith(u8, d.message, "and each fires as one"));
    try testing.expectEqual(@as(usize, 1), out.landings[0].ticks.len);

    // The merged tick keeps BOTH sources in the position map, and the
    // placement's span rides beside them.
    var merged: ?MapEntry = null;
    for (out.map) |entry| {
        if (entry.doc.len == 3) merged = entry;
    }
    const m = merged orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 3), m.doc.len);
    try testing.expectEqual(fx.doc.places[0].span, m.doc[2]);
}

test "score.exportScore: an age output on a runtime without it is refused, nothing emitted" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, place_age);
    defer fx.deinit();
    var out = try exportScoreWithOutputs(
        gpa,
        &fx.doc,
        &fx.derived,
        &.{},
        .{},
        .{ .packet = true, .age = false },
    );
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.event_output_unsupported));
    const d = diagOf(&out, .event_output_unsupported).?;
    try testing.expectEqual(Diag.Severity.err, d.severity);
    try testing.expectEqual(fx.doc.places[0].binds[1].output_span, d.span);
    // Neither its idle track nor its trigger went out.
    try testing.expect(std.mem.indexOf(u8, out.text, "jumpAge") == null);
    try testing.expect(std.mem.indexOf(u8, out.text, "(trigger :target jumpPacket") != null);
    try testing.expect(std.mem.indexOf(u8, out.text, "pacer 0.3.0") == null);
}

test "score.exportScore: a placed position names the child and the placement" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, place_packet);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    const place = fx.doc.places[0];
    const event_span = fx.doc.phrases[0].lanes[0].events[0].span;
    var saw_idle = false;
    var saw_trigger = false;
    for (out.map) |entry| {
        // The idle key names the `:idle` value alone.
        if (entry.doc.len == 1 and std.meta.eql(entry.doc[0], place.binds[0].idle_span)) {
            saw_idle = true;
        }
        // The trigger position at 4b names the phrase event AND the
        // placement that put it there.
        if (entry.doc.len == 2 and std.meta.eql(entry.doc[0], event_span) and
            std.meta.eql(entry.doc[1], place.span))
        {
            saw_trigger = true;
        }
    }
    try testing.expect(saw_idle and saw_trigger);
}

// ---- tests: the origins companion ----

/// The first contribution of `role` in a write, or null.
fn contribution(w: Write, role: Role) ?Contribution {
    for (w.contributions) |c| {
        if (c.role == role) return c;
    }
    return null;
}

/// The write whose first contribution of `role` has exactly `span`.
fn writeWithSpan(out: *const Result, span: Diag.Span, role: Role) ?Write {
    for (out.origins.writes) |w| {
        const c = contribution(w, role) orelse continue;
        if (std.meta.eql(c.span, span)) return w;
    }
    return null;
}

test "score.origins: a placed write names its child, placement, binding and repeat" {
    const gpa = testing.allocator;
    const source = try readRepo(gpa, "docs/plans/tide/proposed.sjon");
    defer gpa.free(source);
    var fx = try support.fromText(gpa, source);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    const place = fx.doc.places[0];
    const event = fx.doc.phrases[0].lanes[0].events[0];
    // The launch events at 23b, 31b and 39b: one event each, one per
    // repetition, so the write names the same child three times and the
    // repeat counts 0, 1, 2.
    var event_repeats: [3]bool = @splat(false);
    for (out.origins.writes) |w| {
        const child = contribution(w, .event) orelse continue;
        try testing.expectEqual(event.span, child.span);
        try testing.expectEqual(@as(?u32, 0), child.place);
        try testing.expectEqual(@as(?u32, 0), child.bind);
        try testing.expectEqual(@as(?u32, 0), child.child);
        event_repeats[child.repeat.?] = true;

        // The `(place …)` and the bind that decided the target ride with
        // the phrase's own contribution.
        const at = contribution(w, .placement).?;
        try testing.expectEqual(place.span, at.span);
        try testing.expectEqual(@as(?u32, 0), at.place);
        const b = contribution(w, .binding).?;
        try testing.expectEqual(place.binds[0].span, b.span);
        try testing.expectEqual(@as(?u32, 0), b.place);
        try testing.expectEqual(@as(?u32, 0), b.bind);

        // …and the placement's own `:at` relation continues the write.
        const rel = contribution(w, .relation).?;
        try testing.expectEqual(time.Relations.Edge.start, rel.edge.?);
        try testing.expectEqualStrings("(start chorus -1b)", source[rel.span.start..rel.span.end]);
    }
    try testing.expectEqualSlices(bool, &.{ true, true, true }, &event_repeats);

    // The nine recall keys: three phrase keyframes, each on every
    // repetition — child 0, 1, 2 and repeat 0, 1, 2 — on binding 1.
    var keys: [3][3]bool = @splat(@splat(false));
    for (out.origins.writes) |w| {
        const key = contribution(w, .keyframe) orelse continue;
        // A placed phrase's key, not a declared lane's: only the placed
        // ones carry the four.
        if (key.place == null) continue;
        try testing.expectEqual(@as(?u32, 0), key.place);
        try testing.expectEqual(@as(?u32, 1), key.bind);
        keys[key.child.?][key.repeat.?] = true;
        const b = contribution(w, .binding).?;
        try testing.expectEqual(place.binds[1].span, b.span);
        try testing.expectEqual(@as(?u32, 1), b.bind);
    }
    for (keys) |row| try testing.expectEqualSlices(bool, &.{ true, true, true }, &row);
}

test "score.origins: a relation-positioned write names the relation, its landmark and offset" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, tide_relations);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    // `shot`'s second key sits on `(start chorus)`: no offset token.
    {
        const w = writeWithSpan(&out, fx.doc.lanes[0].keyframes[1].span, .keyframe).?;
        const key = contribution(w, .keyframe).?;
        try testing.expectEqual(fx.doc.lanes[0].keyframes[1].span, key.span);
        const rel = contribution(w, .relation).?;
        try testing.expectEqual(time.Relations.Edge.start, rel.edge.?);
        try testing.expectEqualStrings("(start chorus)", source_slice(tide_relations, rel.span));
        const token = contribution(w, .landmark_token).?;
        try testing.expectEqualStrings("chorus", source_slice(tide_relations, token.span));
        try testing.expect(contribution(w, .offset) == null);
        const decl = contribution(w, .landmark).?;
        try testing.expectEqual(fx.doc.sections[2].span, decl.span);
        try testing.expectEqual(time.Relations.Edge.start, decl.edge.?);
    }

    // `zoom`'s second key sits on `(end close -1b)`: the offset token
    // rides, and the declaration is the close section's form.
    {
        const w = writeWithSpan(&out, fx.doc.lanes[4].keyframes[1].span, .keyframe).?;
        const rel = contribution(w, .relation).?;
        try testing.expectEqual(time.Relations.Edge.end, rel.edge.?);
        try testing.expectEqualStrings("(end close -1b)", source_slice(tide_relations, rel.span));
        const off = contribution(w, .offset).?;
        try testing.expectEqualStrings("-1b", source_slice(tide_relations, off.span));
        try testing.expectEqual(time.Relations.Edge.end, off.edge.?);
        const decl = contribution(w, .landmark).?;
        try testing.expectEqual(fx.doc.sections[1].span, decl.span);
    }

    // A scene closed by `:dur` names its section; one closed by a
    // relational `:until` names the end relation on its `:dur` position.
    {
        const gpa2 = testing.allocator;
        var small = try support.fromText(gpa2,
            \\(timeline :length 8bar)
            \\(tempo-point :at 0q :qpm 120)
            \\(meter-point :at 0bar :sig [4 4])
            \\(section :name intro :at 0b :dur 4b)
            \\(section :name tail :at 4b :until (end intro))
        );
        defer small.deinit();
        var small_out = try exportScore(gpa2, &small.doc, &small.derived, &.{}, .{});
        defer small_out.deinit();

        var intro_dur = false;
        var tail_dur = false;
        for (small_out.origins.writes) |w| {
            const first = w.contributions[0];
            if (first.role != .section) continue;
            if (first.span.start == small.doc.sections[0].span.start) {
                // A `:dur` scene names only the section.
                try testing.expectEqual(@as(usize, 1), w.contributions.len);
                intro_dur = true;
            } else if (first.span.start == small.doc.sections[1].span.start and
                w.contributions.len > 1)
            {
                // The `:dur` of a relationally closed scene names the end
                // relation too.
                tail_dur = true;
                const rel = contribution(w, .relation).?;
                try testing.expectEqual(time.Relations.Edge.end, rel.edge.?);
                try testing.expectEqualStrings("(end intro)", small_source(rel.span));
            }
        }
        try testing.expect(intro_dur and tail_dur);
    }
}

/// One span of the fixture text these relation tests were read from.
fn source_slice(source: []const u8, span: Diag.Span) []const u8 {
    return source[span.start..span.end];
}

fn small_source(span: Diag.Span) []const u8 {
    const text =
        \\(timeline :length 8bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name intro :at 0b :dur 4b)
        \\(section :name tail :at 4b :until (end intro))
    ;
    return text[span.start..span.end];
}

test "score.origins: a legacy clip's onset carries its clip index and repeat" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, tide_relations);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    // The `launch` clip's one note, played three times: child 0, repeat
    // 0..2, and the clip's index on its lane as the place.
    var repeats: [3]bool = @splat(false);
    var saw_clip = false;
    for (out.origins.writes) |w| {
        const note = contribution(w, .note) orelse continue;
        if (note.child == null) continue;
        try testing.expectEqual(@as(?u32, 0), note.place);
        try testing.expect(note.bind == null);
        try testing.expectEqual(@as(?u32, 0), note.child);
        repeats[note.repeat.?] = true;
        // The clip's own form is the contribution that placed it.
        const clip = contribution(w, .clip).?;
        try testing.expectEqual(fx.doc.lanes[8].clips[0].span, clip.span);
        try testing.expectEqual(@as(?u32, 0), clip.place);
        saw_clip = true;
    }
    try testing.expect(saw_clip);
    try testing.expectEqualSlices(bool, &.{ true, true, true }, &repeats);
}

test "score.origins: three origin records land on their landmarks' ticks and declarations" {
    const gpa = testing.allocator;
    const source = try readRepo(gpa, "docs/plans/tide/proposed.sjon");
    defer gpa.free(source);
    var fx = try support.fromText(gpa, source);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 3), out.origins.origins.len);
    const records = out.origins.origins;
    const want = [_]struct {
        lane: u32,
        tick: i64,
        form: []const u8,
        target: []const u8,
        declaration: Diag.Span,
    }{
        .{
            .lane = 1,
            .tick = 8 * Grid.TPQ,
            .form = "(at-cue call)",
            .target = "call",
            .declaration = fx.doc.cues[0].span,
        },
        .{
            .lane = 2,
            .tick = 24 * Grid.TPQ,
            .form = "(at-cue accent)",
            .target = "accent",
            .declaration = fx.doc.cues[1].span,
        },
        .{
            .lane = 3,
            .tick = 16 * Grid.TPQ,
            .form = "(start close)",
            .target = "close",
            .declaration = fx.doc.sections[1].span,
        },
    };
    for (records, want) |got, w| {
        try testing.expectEqual(w.lane, got.lane);
        try testing.expectEqual(doc.Origin.Kind.since, got.kind);
        try testing.expectEqual(w.tick, got.from.tick);
        try testing.expectEqualStrings(w.form, source[got.from.form.start..got.from.form.end]);
        try testing.expectEqualStrings(
            w.target,
            source[got.from.target.start..got.from.target.end],
        );
        try testing.expectEqual(w.declaration, got.from.declaration);
        try testing.expect(got.until == null);
    }
}

test "score.origins: a progress origin reports both ends and its outside rule" {
    const gpa = testing.allocator;
    var fx = try support.fromText(gpa, origins_doc);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    // `push` (clamp) and `water` (extend): two records, each with both
    // ends resolved to the close section's edges.
    var found = [_]bool{ false, false };
    for (out.origins.origins) |rec| {
        const lane = fx.doc.lanes[rec.lane];
        if (std.mem.eql(u8, lane.name, "push")) {
            try testing.expectEqual(doc.Origin.Outside.clamp, rec.outside);
            found[0] = true;
        } else if (std.mem.eql(u8, lane.name, "water")) {
            try testing.expectEqual(doc.Origin.Outside.extend, rec.outside);
            found[1] = true;
        } else continue;
        try testing.expectEqual(doc.Origin.Kind.progress, rec.kind);
        const until = rec.until.?;
        try testing.expectEqual(16 * Grid.TPQ, rec.from.tick);
        try testing.expectEqual(24 * Grid.TPQ, until.tick);
        try testing.expectEqual(time.Relations.Edge.end, until.edge);
    }
    try testing.expect(found[0] and found[1]);
}

test "score.origins: the map is untouched — origins never change its bytes" {
    const gpa = testing.allocator;
    const source = try readRepo(gpa, "docs/plans/tide/proposed.sjon");
    defer gpa.free(source);
    var fx = try support.fromText(gpa, source);
    defer fx.deinit();
    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();

    // The map's own encoded bytes are identical whether or not a
    // companion is read after them: the encoder reads only `map`.
    const map_len = @import("../TprAbi.zig").mapEncodedLen(out.map);
    const a = try gpa.alloc(u8, map_len);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, map_len);
    defer gpa.free(b);
    const TprAbi = @import("../TprAbi.zig");
    _ = try TprAbi.encodeMap(out.map, a);
    const writes = out.origins.writes.len;
    try testing.expect(writes > 0);
    _ = try TprAbi.encodeMap(out.map, b);
    try testing.expectEqualSlices(u8, a, b);
}

test "score.exportScore: the Tide proposal exports its baseline's score" {
    // The headline: `corpus/place-tide/doc.sjon` — the design input written
    // with `(place …)` — exports what the absolute baseline does, from the
    // transport on, cue comments aside.
    const gpa = testing.allocator;
    const source = try readRepo(gpa, "corpus/place-tide/doc.sjon");
    defer gpa.free(source);
    var fx = try support.fromText(gpa, source);
    defer fx.deinit();
    try testing.expectEqual(@as(usize, 0), fx.derived.diags.items().len);

    var out = try exportScore(gpa, &fx.doc, &fx.derived, &.{}, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 0), out.diags.items().len);

    const want = try readRepo(gpa, "docs/plans/tide/expected/baseline.score.sjon");
    defer gpa.free(want);
    const got = try fromTransport(gpa, out.text);
    defer gpa.free(got);
    const twin = try fromTransport(gpa, want);
    defer gpa.free(twin);
    try testing.expectEqualStrings(twin, got);
}
