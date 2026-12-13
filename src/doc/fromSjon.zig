//! Tree → `Doc`: validate a `(timeline …)` source, then walk it once.
//!
//! Two vocabularies meet here and neither re-spells the other. What a
//! MANIFEST can say — a key's type, its range, its unit, which keys a
//! `:kind` admits, how many of a set may be present — is said in
//! `schema/tempura.sjon` and rides across under one tempura code,
//! `sjon_diagnostic`, keeping SJON's own message and span. What a schema
//! cannot see — document ORDER, which root follows which, the file an
//! anchor names, a relation between two forms — is checked here, each
//! with the offending form's span (plan 02, "The document"; the
//! manifest's header lists the same split from the other side).
//!
//! **The walk is total.** Every key is read with an `orelse`, never an
//! unwrap: a document that SJON already refused still lowers as far as
//! it goes, because an editor asking "what is wrong with this file"
//! wants every complaint at once and not the first one. Nothing here
//! asserts on user input.
//!
//! **Positions resolve through the document's OWN map.** With no
//! conductor that is what plan 03 says; an anchored document's map is
//! the anchored half's. The map is needed to resolve `:length` and
//! `:length` is needed to build the map, so the circle is cut in three
//! derives:
//!
//!   1. the METER ticks, resolved incrementally — a meter point's `:at`
//!      in `bar` or `b` counts through the meters BEFORE it, which is
//!      well-founded because `s` is forbidden on the form (plan 03);
//!   2. a PROVISIONAL map over both tables with length 0, which answers
//!      every `q` / `t` / `bar` / `b` / `s` literal in the document
//!      exactly as the final one will (a `bar` past the bar table
//!      extrapolates from the meter in force, and the tempo table does
//!      not depend on the length at all);
//!   3. the FINAL map, once `:length` is known — authored, or the end of
//!      the last event or clip rounded up to a bar, which is one more
//!      derive whose bar table stops on exactly that bar line.
//!
//! Only the final derive's diagnostics are forwarded, so a defect in the
//! tempo table is reported once and not three times.
//!
//! The rules that read the finished VALUE rather than the tree — an
//! anchor's bytes, two notes overlapping, a clip's phrase, a scene's
//! name — live in `checks.zig`, which this walk calls at the points
//! where each becomes answerable.
//!
//! **A relation is resolved ONCE, with every landmark declared.** A
//! position slot takes a literal or a relation to a landmark
//! (`(start close)`, `(end close -1b)`, `(at-cue accent 0.25b)`), and a
//! landmark may be written against one declared LATER. So sections and
//! cues are first read as DEFINITIONS — a literal resolves where it
//! always did, a relation is only named — and then, once the last of them
//! is in, `Relations.resolve` settles the lot in dependency order and
//! says what never could (`time/Relations.zig`). What settled is kept on
//! the document and the lanes' content lands on it. A failed relation
//! drops its slot exactly as a bad literal does, with one exception: a
//! section that closes before it opens stays, empty.

const std = @import("std");
const sjon = @import("sjon");

const Diag = @import("../Diag.zig");
const Grid = @import("../time/Grid.zig");
const Pos = @import("../time/Pos.zig");
const Relations = @import("../time/Relations.zig");
const Schema = @import("../Schema.zig");
const TimeMap = @import("../time/TimeMap.zig");
const Doc = @import("Value.zig");
const Resolver = @import("Resolver.zig");
const bridge_it = @import("bridge_it.zig");
const bridge_smf = @import("bridge_smf.zig");
const checks = @import("checks.zig");
const narrow = @import("narrow.zig");
const itf = @import("../itf/itf.zig");
const smf = @import("../smf/smf.zig");

const Ast = sjon.Ast;
const NodeIndex = Ast.NodeIndex;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Explicit error set. A defective DOCUMENT is never an error here — it
/// IS the diagnostics on the returned result (the SJON discipline).
pub const Error = error{OutOfMemory};

/// The slot-local defaults, restated.
///
/// SJON's materialized-defaults overlay is keyed by a GLOBAL form
/// lookup, so `note`, `keyframe` and `clip` — declared local to
/// `(lane …)` so that `note` may be tempura's timeline event while
/// midivia's `note` verb keeps its own meaning — never receive entries
/// (pacer hit the same wall with `(key :ease)` and seeded its program
/// table by hand). These four are read out of the manifest by the test
/// at the bottom of this file, so a `:default` that moves there breaks
/// the build rather than drifting.
const default_vel: u7 = 100;
const default_repeat: u32 = 1;
const default_transpose: i8 = 0;
const default_ease = "linear";

/// A note's `:ch` default is "the lane's `:ch`, or 1" — a default that
/// copies another key, so the manifest cannot declare it. A lane's `:ch`
/// is a BINDING key and a bound lane has no notes, so the fallback is
/// always the 1, which is 0 on the wire.
const default_note_ch: u4 = 0;

/// What `fromSource` returns: the document, the map its positions
/// resolved through, and the report.
///
/// `doc` and `map` own their arenas and `diags` owns its messages; the
/// result borrows nothing from the source or from the schema.
pub const Result = struct {
    doc: Doc.Doc,
    diags: Diag.List,
    map: TimeMap.TimeMap,

    /// Frees all three — the document with its tiers, its map and the
    /// report. A caller that keeps the document or the map past the
    /// result takes it out first and frees the rest alone.
    pub fn deinit(self: *Result) void {
        self.doc.deinit();
        self.map.deinit();
        self.diags.deinit();
    }

    /// The first diagnostic carrying `code`, or null. The test and
    /// debug helper; production consumers walk `diags.items()`.
    pub fn findDiag(self: *const Result, code: Diag.Code) ?Diag.Diagnostic {
        for (self.diags.items()) |d| {
            if (d.code == code) return d;
        }
        return null;
    }
};

/// Validate one `(timeline …)` source against the preloaded bundle and
/// lower it to a `Doc`.
///
/// `schema` is borrowed FOR THE CALL ONLY: the result keeps no reference
/// to it, because every string it needed was copied into the document's
/// arena and the SJON tree it was validated against is released before
/// this function returns. `resolver` is how this host reads an anchor's
/// bytes; `null` means nothing was asked to read anything, and a
/// by-reference anchor is then recorded unresolved and silent.
pub fn fromSource(
    gpa: Allocator,
    schema: *const Schema,
    source: [:0]const u8,
    resolver: ?Resolver.Resolver,
) Error!Result {
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();

    var validated = try Schema.validate(gpa, schema, source);
    defer validated.deinit();
    for (validated.diagnostics) |d| {
        try diags.add(
            .sjon_diagnostic,
            switch (d.severity) {
                .err => .err,
                .warning => .warning,
            },
            .{ .start = d.span.start, .end = d.span.end },
            "{s}",
            .{d.message},
        );
    }

    const loaded = try loadValidated(
        gpa,
        &validated,
        source,
        validated.data_forest,
        resolver,
        &diags,
    );
    return .{ .doc = loaded.doc, .diags = diags, .map = loaded.map };
}

/// The walk's second door: a forest ALREADY validated by the caller's own
/// (wider) preload, with `source` the text its spans index. A composing
/// host hands over exactly the roots it judged tempura's, in document
/// order; the SJON diagnostics of the caller's own pass are the caller's
/// to report, so this result carries tempura's own only. Everything the
/// walk copies lands in the document's arena, so the result keeps no
/// reference to `validated`, `source` or `resolver` (fromSource's rule).
pub fn fromForest(
    gpa: Allocator,
    validated: *const sjon.Host.HostResult,
    source: [:0]const u8,
    forest: []const Ast.NodeIndex,
    resolver: ?Resolver.Resolver,
) Error!Result {
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    const loaded = try loadValidated(gpa, validated, source, forest, resolver, &diags);
    return .{ .doc = loaded.doc, .diags = diags, .map = loaded.map };
}

const LoadedForest = struct { doc: Doc.Doc, map: TimeMap.TimeMap };

/// The shared tail of both doors. Borrows `diags`: the caller owns the
/// list (already seeded, in fromSource's case, with the sjon_diagnostic
/// copies, so insertion order stays the report's print order) and packs
/// it into the Result itself.
fn loadValidated(
    gpa: Allocator,
    validated: *const sjon.Host.HostResult,
    source: [:0]const u8,
    forest: []const Ast.NodeIndex,
    resolver: ?Resolver.Resolver,
    diags: *Diag.List,
) Error!LoadedForest {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();

    var ctx: Ctx = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .tree = &validated.tree,
        .source = source,
        .view = .init(&validated.tree, &validated.materialized_defaults),
        .diags = diags,
        .resolver = resolver,
    };

    var doc = try ctx.walk(forest);
    // The arena's `errdefer` above frees the document's own slices; the
    // tiers each own an arena of their own, which it does not reach.
    errdefer releaseTiers(&doc);
    const map = try ctx.finalMap(&doc);
    doc.arena = arena;
    doc.invariants();
    return .{ .doc = doc, .map = map };
}

/// Release the arenas the inline tiers own, on a load that failed after
/// `readTiers` handed them over. A finished document releases them in
/// `Doc.deinit`; this is the same loop for one that never finished, whose
/// own arena is `undefined` until `loadValidated` sets it.
fn releaseTiers(doc: *Doc.Doc) void {
    for (doc.midi) |*t| t.sequence.deinit();
    for (doc.it) |*t| t.module.deinit();
}

/// Where a document's content ends — plan 02's `:length` default before
/// the round-up: "the end of the last event or clip".
///
/// Stated over a FINISHED value, so the load (`Ctx.finalMap`), `mapOf`
/// and `time/derive.zig` compute one number: a native note's `at + dur`,
/// a keyframe's `at`, and a clip's whole WINDOW (`Clip.window`) whether
/// or not anything sounds in it. A phrase's own lanes count for nothing
/// — they sound where a clip puts them and the clip's window already
/// says where that is — and a bound lane's content counts for nothing
/// either, because it is the ANCHOR's material and the document did not
/// place it.
///
/// Saturating throughout: every term is user arithmetic.
pub fn contentEnd(doc: *const Doc.Doc) i64 {
    var end: i64 = 0;
    for (doc.lanes) |lane| {
        for (lane.notes) |n| end = @max(end, n.at +| n.dur);
        for (lane.keyframes) |k| end = @max(end, k.at);
        for (lane.clips) |c| {
            const phrase = doc.phraseByName(c.phrase) orelse continue;
            end = @max(end, c.at +| @max(0, c.window(phrase)));
        }
    }
    // A placement's whole window counts as a clip's does: the phrase's
    // length times its plays, from `at`, whether or not anything sounds.
    for (doc.places) |p| {
        const phrase = doc.phraseByName(p.phrase) orelse continue;
        end = @max(end, p.at +| (phrase.length *| p.plays()));
    }
    return end;
}

/// The points a document's map is built from, and where its conductor's
/// own material ends — what `timeTables` answers. The slices are
/// BORROWED: from the document, from the conductor they were read out
/// of, or from the placeholder's static tables.
pub const TimeTables = struct {
    tempo: []const Doc.TempoPoint,
    meter: []const Doc.MeterPoint,
    /// `Conductor.end`: the other half of plan 02's `:length` default
    /// for a conducted document. Zero for one timed by its own points or
    /// by the placeholder.
    end: i64 = 0,
};

/// Plan 03's placeholder: 120 quarter notes per minute in `[4 4]`, SMF's
/// own default. `500 000` is an INTEGER, so the placeholder never forces
/// the f64 path on a map that would otherwise be exact.
const placeholder_tempo = [_]Doc.TempoPoint{.{ .tick = 0, .tempo = .{ .us = 500_000 } }};
const placeholder_meter = [_]Doc.MeterPoint{.{ .tick = 0, .n = 4, .d = 4 }};

/// THE rule for which points time a document — plan 03's "Three
/// conductors" in one function, which the load (`Ctx.derive`), `mapOf`
/// and `time/derive.conduct` all call, so that one document has one map:
///
///   * no `:conductor`: the document's own `(tempo-point …)` and
///     `(meter-point …)` (rule 1);
///   * a conductor that could be produced — `cond`, from `conductorOf`
///     (rules 2 and 3): its tables;
///   * a conductor that could NOT be — an anchor that is absent, whose
///     file is not in hand, or does not read — the placeholder. The
///     document's own points never time a conducted document: they are
///     `conductor_conflict` (plan 02: one owner of time), and the
///     `anchor_unavailable` both layers raise says the placeholder is
///     what every position gets.
pub fn timeTables(doc: *const Doc.Doc, cond: ?TimeTables) TimeTables {
    if (doc.conductor == null) return .{ .tempo = doc.tempo, .meter = doc.meter };
    return cond orelse .{ .tempo = &placeholder_tempo, .meter = &placeholder_meter };
}

/// Plan 02's `:length` default under `tables`: `content` — the end of
/// the last event or clip — rounded UP to a bar, and 0 for a document
/// with none.
///
/// The round-up falls out of `TimeMap`'s own bar table, which appends
/// bar starts until one lands at or past the length it was given, so
/// the LAST entry of a probe derived over `content` is exactly that bar
/// line. The probe's report is dropped: the map derived at the length
/// this answers says everything the probe would, once.
pub fn defaultLength(
    gpa: Allocator,
    tables: TimeTables,
    content: i64,
    end: TimeMap.End,
) Error!i64 {
    if (content <= 0) return 0;
    // No frame state: the probe answers only the bar table's round-up,
    // and no position ever resolves against it.
    var probe = try TimeMap.derive(gpa, tables.tempo, tables.meter, content, end, null);
    defer probe.deinit();
    const bars = probe.map.bars;
    return if (bars.len == 0) content else bars[bars.len - 1];
}

/// The map a `Doc` resolves its positions against — `Result.map`, from
/// the finished value alone.
///
/// The document layer owns the map. `fromSource` builds one while it
/// walks and stores it on the result; a consumer that holds a `Doc` and
/// wants the same answer calls this rather than re-deriving, because
/// "the same answer" is the whole point: the edit engine spells a
/// position with it, the exporters measure with it, and two copies of
/// plan 02's `:length` rule would be two documents.
///
/// It reproduces `finalMap` exactly, because both are `timeTables` over
/// `conductorOf`'s answer and `defaultLength` over `contentEnd` and the
/// conductor's own end.
///
/// The conductor's own diagnostics are dropped: a caller holding a `Doc`
/// has already been handed them by the load that produced it, and a map
/// is not the place to hear them twice. So is `anchor_unavailable` for
/// a placeholder (`conductedPlaceholder`), which the load raised.
///
/// Caller releases with `map.deinit()`.
pub fn mapOf(gpa: Allocator, doc: *const Doc.Doc) Error!TimeMap.TimeMap {
    doc.invariants();
    var cond: ?Conductor = null;
    defer if (cond) |*c| c.deinit();
    if (doc.conductor) |id| cond = try conductorOf(gpa, doc, id, doc.conductor_bytes);

    const tables = timeTables(doc, if (cond) |*c| c.tables() else null);
    const length = doc.length orelse
        try defaultLength(gpa, tables, @max(contentEnd(doc), tables.end), doc.end);

    var final = try TimeMap.derive(gpa, tables.tempo, tables.meter, length, doc.end, doc.frames());
    final.diags.deinit();
    return final.map;
}

// ---------------------------------------------------------------------
// The walk
// ---------------------------------------------------------------------

/// A derived map and its report, so the caller says which half it wants:
/// the two provisional passes keep the map and drop the report, and the
/// final pass forwards both.
const Derived = struct {
    map: TimeMap.TimeMap,
    diags: Diag.List,

    fn deinit(self: *Derived) void {
        self.map.deinit();
        self.diags.deinit();
    }

    /// Keep the map, drop the report — a provisional derive says nothing
    /// the final one will not say again.
    fn intoMap(self: *Derived) TimeMap.TimeMap {
        self.diags.deinit();
        return self.map;
    }
};

/// What a top-level form is, for this walk.
const Root = enum {
    timeline,
    anchor,
    tempo_point,
    meter_point,
    section,
    cue,
    lane,
    phrase,
    place,
    smf_dump,
    /// A `(midi/mtrk …)` root: part of the dump the `(midi/smf …)`
    /// before it opened, never a dump of its own. An SMF dump is SEVERAL
    /// roots — the header and one per track — which is the one place the
    /// two tiers differ in shape (an `(it/module …)` holds everything).
    smf_track,
    it_dump,
    passthrough,
    /// A relation form at the top level. A relation is a position VALUE:
    /// there is no slot for it there, and passing it through as a pacer
    /// root would hand an exporter a form no vocabulary declares.
    relation,
};

/// One inline dump, as the partition found it: the anchor it follows,
/// what it is, and the roots it spans inside the walk's flat root list.
const Dump = struct {
    anchor: u32,
    kind: Doc.AnchorKind,
    start: u32,
    len: u32,
};

/// The roots of one document sorted by what each is, in document order
/// — the walk's scratch. These lists come from the gpa and die with the
/// walk rather than with the document: the document's arena frees
/// nothing until the document itself does, and a walk's bookkeeping has
/// no business outliving the walk.
const Partition = struct {
    timelines: std.ArrayList(NodeIndex) = .empty,
    anchors: std.ArrayList(NodeIndex) = .empty,
    tempo: std.ArrayList(NodeIndex) = .empty,
    meter: std.ArrayList(NodeIndex) = .empty,
    sections: std.ArrayList(NodeIndex) = .empty,
    cues: std.ArrayList(NodeIndex) = .empty,
    lanes: std.ArrayList(NodeIndex) = .empty,
    phrases: std.ArrayList(NodeIndex) = .empty,
    places: std.ArrayList(NodeIndex) = .empty,
    passthrough: std.ArrayList(NodeIndex) = .empty,
    /// How many inline dumps paired with each anchor, by position.
    dumps_per_anchor: std.ArrayList(u32) = .empty,
    /// The inline dumps themselves: one entry per dump, each naming the
    /// anchor it follows and its own roots inside `dump_roots`.
    dumps: std.ArrayList(Dump) = .empty,
    dump_roots: std.ArrayList(NodeIndex) = .empty,

    fn deinit(self: *Partition, gpa: Allocator) void {
        self.timelines.deinit(gpa);
        self.anchors.deinit(gpa);
        self.tempo.deinit(gpa);
        self.meter.deinit(gpa);
        self.sections.deinit(gpa);
        self.cues.deinit(gpa);
        self.lanes.deinit(gpa);
        self.phrases.deinit(gpa);
        self.places.deinit(gpa);
        self.passthrough.deinit(gpa);
        self.dumps_per_anchor.deinit(gpa);
        self.dumps.deinit(gpa);
        self.dump_roots.deinit(gpa);
    }

    /// Open a dump after the last anchor — the positional pairing of
    /// plan 02, "(anchor …)": a dump belongs to the anchor it FOLLOWS,
    /// one per anchor. Answers how many dumps that anchor now has, so
    /// the caller can say `anchor_dump_duplicate` on a second, and null
    /// when no anchor precedes the dump at all.
    fn openDump(self: *Partition, gpa: Allocator, idx: NodeIndex, kind: Doc.AnchorKind) Error!?u32 {
        if (self.dumps_per_anchor.items.len == 0) return null;
        const last = &self.dumps_per_anchor.items[self.dumps_per_anchor.items.len - 1];
        last.* += 1;
        try self.dumps.append(gpa, .{
            .anchor = @intCast(self.dumps_per_anchor.items.len - 1),
            .kind = kind,
            .start = @intCast(self.dump_roots.items.len),
            .len = 1,
        });
        try self.dump_roots.append(gpa, idx);
        return last.*;
    }

    /// Add a `(midi/mtrk …)` to the SMF dump still open ahead of it —
    /// the header before it, with no other root in between — or answer
    /// false when no such dump is open.
    fn addTrack(self: *Partition, gpa: Allocator, idx: NodeIndex) Error!bool {
        if (self.dumps.items.len == 0) return false;
        const last = &self.dumps.items[self.dumps.items.len - 1];
        if (last.kind != .smf or last.start + last.len != self.dump_roots.items.len) return false;
        last.len += 1;
        try self.dump_roots.append(gpa, idx);
        return true;
    }
};

/// One `(section …)` as read, before anything is settled: the form's two
/// edges as `Relations` takes them, and what only the document keeps.
const SectionRead = struct {
    def: Relations.SectionDef,
    /// `:until` when it is a literal — kept on the document as written.
    until_lit: ?Pos.Literal = null,
    /// The `:dur` node when the start is a relation: measured, and said
    /// when it will not measure, once that start has settled.
    dur_node: ?NodeIndex = null,
    /// The form lacks something a landmark needs, and is dropped whatever
    /// settles. Its own complaint has been made.
    dropped: bool = true,
};

/// One `(cue …)` as read, the same way.
const CueRead = struct {
    /// The label a host shows; `def.id` is the name a relation lands on.
    name: []const u8,
    id: ?[]const u8,
    def: Relations.CueDef,
    dropped: bool = true,
};

/// One position edge of a landmark as read: what `Relations` is given, and
/// the literal when it was one.
const EdgeRead = struct { def: Relations.Definition, lit: ?Pos.Literal = null };

/// Head text to `Root`, for the nine roots plan 02 and Tide slice 3
/// declare. The three relation heads are refused (`Root.relation`);
/// everything else at the top level is pacer's and passes through.
const root_heads = [_]struct { []const u8, Root }{
    .{ "timeline", .timeline },
    .{ "anchor", .anchor },
    .{ "tempo-point", .tempo_point },
    .{ "meter-point", .meter_point },
    .{ "section", .section },
    .{ "cue", .cue },
    .{ "lane", .lane },
    .{ "phrase", .phrase },
    .{ "place", .place },
};

const Ctx = struct {
    gpa: Allocator,
    /// The document's arena. Every name, slice and source copy lands
    /// here; nothing outlives `Doc.deinit`.
    arena: Allocator,
    tree: *const Ast.Tree,
    source: [:0]const u8,
    /// Author value first, the manifest's `:default` second — for the
    /// GLOBAL forms (see `default_vel`'s note for the rest).
    view: sjon.EffectiveView.EffectiveView,
    diags: *Diag.List,
    resolver: ?Resolver.Resolver,

    /// The map every position resolves against, and whether it is live
    /// (the incremental meter pass replaces it once per point).
    map: TimeMap.TimeMap = undefined,
    map_live: bool = false,

    /// The document's own tempo and meter tables, in document order.
    tempo: []Doc.TempoPoint = &.{},
    meter: []Doc.MeterPoint = &.{},
    conductor: ?[]const u8 = null,
    end: TimeMap.End = .hold,
    /// Whether any position literal the walk has met names `f` — the
    /// derived half of the frame state, copied onto the document at the
    /// end of the walk (`Doc.wrote_frames`, the printer's per-document
    /// rule). Marked where the literal is MET, before any refusal is
    /// decided: authored intent, per `Doc.wrote_frames`'s own rule.
    wrote_frames: bool = false,

    /// The document's settled landmarks, from `settleLandmarks` until the
    /// end of the walk: what a relation written on a lane's content is
    /// landed against.
    tables: ?*const Relations.Tables = null,

    /// The CONDUCTOR's tables and where its material ends, copied into
    /// the document's arena out of the tier or the verified bytes the
    /// `(timeline :conductor …)` names (plan 03, "Three conductors").
    /// Null when there is none to read, and `timeTables` then says what
    /// times the document instead.
    cond: ?TimeTables = null,

    fn emit(
        self: *Ctx,
        code: Diag.Code,
        span: Ast.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) Error!void {
        try self.diags.add(code, .err, .{ .start = span.start, .end = span.end }, fmt, args);
    }

    /// `emit`, at WARNING severity — the value is usable, and something
    /// about it is not what the document said (`Severity.warning`'s own
    /// definition). `frame_inexact` is the current caller.
    fn warn(
        self: *Ctx,
        code: Diag.Code,
        span: Ast.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) Error!void {
        try self.diags.add(code, .warning, .{ .start = span.start, .end = span.end }, fmt, args);
    }

    /// Replace the working map, freeing the one it stands in for.
    fn setMap(self: *Ctx, map: TimeMap.TimeMap) void {
        if (self.map_live) self.map.deinit();
        self.map = map;
        self.map_live = true;
    }

    fn dropMap(self: *Ctx) void {
        if (self.map_live) self.map.deinit();
        self.map_live = false;
    }

    fn classify(self: *const Ctx, idx: NodeIndex) ?Root {
        const tree = self.tree;
        if (tree.tagOf(idx) != .form) return null;
        const hdr = tree.formHeader(idx);
        const ns = hdr.namespace;

        // The hosted tiers first. A qualified head is unambiguous and a
        // bare one resolves to the single manifest that declares it —
        // the four share no head (plan 02, "Collisions, checked").
        if (std.mem.eql(u8, hdr.head, "smf") and nsIs(ns, "midi")) return .smf_dump;
        if (std.mem.eql(u8, hdr.head, "mtrk") and nsIs(ns, "midi")) return .smf_track;
        if (std.mem.eql(u8, hdr.head, "module") and nsIs(ns, "it")) return .it_dump;
        if (ns) |n| {
            if (!std.mem.eql(u8, n, "tempura")) return .passthrough;
        }
        if (Doc.Edge.ofHead(hdr.head) != null) return .relation;
        for (root_heads) |entry| {
            if (std.mem.eql(u8, hdr.head, entry[0])) return entry[1];
        }
        return .passthrough;
    }

    /// Sort the forest's roots by what each is, and pair every inline
    /// dump with the anchor before it. The complaints a root can earn
    /// here — a dump or a track with nothing to belong to, a second dump
    /// on one anchor — are said as they are met, in document order.
    fn partition(self: *Ctx, forest: []const NodeIndex) Error!Partition {
        var p: Partition = .{};
        errdefer p.deinit(self.gpa);
        for (forest) |idx| {
            const what = self.classify(idx) orelse continue;
            switch (what) {
                .timeline => try p.timelines.append(self.gpa, idx),
                .anchor => {
                    try p.anchors.append(self.gpa, idx);
                    try p.dumps_per_anchor.append(self.gpa, 0);
                },
                .tempo_point => try p.tempo.append(self.gpa, idx),
                .meter_point => try p.meter.append(self.gpa, idx),
                .section => try p.sections.append(self.gpa, idx),
                .cue => try p.cues.append(self.gpa, idx),
                .lane => try p.lanes.append(self.gpa, idx),
                .phrase => try p.phrases.append(self.gpa, idx),
                .place => try p.places.append(self.gpa, idx),
                .relation => try self.emit(
                    .relation_invalid,
                    self.tree.spanOf(idx),
                    "a relation is a position written inside a form, as in " ++
                        "(section :at (start close)), and is never a document root",
                    .{},
                ),
                .passthrough => try p.passthrough.append(self.gpa, idx),
                .smf_dump, .it_dump => {
                    const kind: Doc.AnchorKind = if (what == .smf_dump) .smf else .it;
                    const count = (try p.openDump(self.gpa, idx, kind)) orelse {
                        try self.emit(
                            .anchor_missing,
                            self.tree.spanOf(idx),
                            "an inline dump with no (anchor …) before it belongs to nothing",
                            .{},
                        );
                        continue;
                    };
                    if (count > 1) try self.emit(
                        .anchor_dump_duplicate,
                        self.tree.spanOf(idx),
                        "the anchor this dump follows already has one; " ++
                            "the pairing is positional and one dump per anchor",
                        .{},
                    );
                },
                // A track belongs to the header before it. One with no
                // header belongs to nothing, which is the same complaint
                // an orphan dump gets.
                .smf_track => if (!try p.addTrack(self.gpa, idx)) try self.emit(
                    .anchor_missing,
                    self.tree.spanOf(idx),
                    "a (midi/mtrk …) with no (midi/smf …) before it belongs to no dump",
                    .{},
                ),
            }
        }
        return p;
    }

    /// The header: one `(timeline …)`, and the document's first root.
    /// Every complaint is said and the first one is read regardless —
    /// the walk is total.
    fn readTimeline(
        self: *Ctx,
        doc: *Doc.Doc,
        forest: []const NodeIndex,
        timelines: []const NodeIndex,
    ) Error!void {
        if (timelines.len == 0) {
            try self.emit(
                .timeline_missing,
                .{ .start = 0, .end = 0 },
                "the document has no (timeline …) root",
                .{},
            );
            return;
        }
        for (timelines[1..]) |extra| {
            try self.emit(
                .timeline_duplicate,
                self.tree.spanOf(extra),
                "a second (timeline …) root; there is one per document",
                .{},
            );
        }
        if (!(forest.len > 0 and forest[0] == timelines[0])) {
            try self.emit(
                .timeline_missing,
                self.tree.spanOf(timelines[0]),
                "(timeline …) is not the document's first root",
                .{},
            );
        }
        try self.readHeader(doc, timelines[0]);
    }

    /// A conducted document has one owner of time: every tempo or meter
    /// point of its own is `conductor_conflict`.
    fn conductorConflicts(
        self: *Ctx,
        tempo: []const NodeIndex,
        meter: []const NodeIndex,
    ) Error!void {
        for ([_][]const NodeIndex{ tempo, meter }) |set| {
            for (set) |idx| try self.emit(
                .conductor_conflict,
                self.tree.spanOf(idx),
                "this document names a :conductor, and a conducted document has one owner of time",
                .{},
            );
        }
    }

    /// `:length`, resolved where the walk always resolved it — after the
    /// lanes, so its complaint (if any) follows theirs.
    fn readLength(self: *Ctx, doc: *Doc.Doc, timeline: NodeIndex) Error!void {
        const children = self.tree.formHeader(timeline).children;
        const node = kvNode(self.tree, children, "length");
        const span = self.tree.spanOf(node orelse timeline);
        doc.length_span = .{ .start = span.start, .end = span.end };
        const length_node = node orelse return;
        doc.length_lit = literalOf(self.tree, length_node);
        if (doc.length_lit) |lit| {
            if (lit.unit == .f) self.wrote_frames = true;
        }
        doc.length = try self.resolve(length_node);
    }

    fn walk(self: *Ctx, forest: []const NodeIndex) Error!Doc.Doc {
        var doc: Doc.Doc = .{ .arena = undefined };
        var roots = try self.partition(forest);
        defer roots.deinit(self.gpa);

        // ---- the header: one (timeline …), and the document's first ----
        try self.readTimeline(&doc, forest, roots.timelines.items);
        self.conductor = doc.conductor;
        self.end = doc.end;

        // ---- the two maps ----
        try self.readMeterPoints(roots.meter.items);
        try self.readTempoPoints(roots.tempo.items);
        doc.tempo = self.tempo;
        doc.meter = self.meter;
        if (self.conductor != null) {
            try self.conductorConflicts(roots.tempo.items, roots.meter.items);
        }

        // ---- the anchors and the dumps they pair with ----
        //
        // Both come BEFORE the provisional map, and neither needs one:
        // an anchor has no position on it and a dump's `:at` is its
        // file's own tick, never the document's grid. The map, on the
        // other hand, may need THEM — a conducted document's tempo and
        // meter come out of the tier (plan 03, "Three conductors").
        doc.anchors = try self.readAnchors(roots.anchors.items, roots.dumps_per_anchor.items);
        try self.readTiers(&doc, roots.dumps.items, roots.dump_roots.items, roots.anchors.items);
        // From here the tiers are the document's, and a failure anywhere
        // below would drop them with it: each owns a gpa-backed arena
        // the document's arena does not free.
        errdefer releaseTiers(&doc);
        try self.conductorTables(&doc);

        // ---- the provisional map, and everything that resolves on it ----
        var provisional = try self.derive(&doc, 0);
        self.setMap(provisional.intoMap());
        defer self.dropMap();

        // ---- the landmarks, then everything that lands on them ----
        //
        // Read as definitions first, settled together afterwards: the one
        // resolution of the document, after the last landmark is declared
        // so a forward reference is no special case.
        const sections = try self.readSections(roots.sections.items);
        defer self.gpa.free(sections);
        const cues = try self.readCues(roots.cues.items);
        defer self.gpa.free(cues);
        var settled = try self.settleLandmarks(&doc, sections, cues);
        defer settled.deinit();
        self.tables = &settled.tables;

        doc.phrases = try self.readPhrases(roots.phrases.items);
        doc.lanes = try self.readLanes(roots.lanes.items, &doc);
        doc.places = try self.readPlaces(forest, roots.places.items);
        doc.passthrough = try self.readPassthrough(roots.passthrough.items);
        if (roots.timelines.items.len > 0) try self.readLength(&doc, roots.timelines.items[0]);
        // The derived half of the frame state, once every literal has
        // been met — a position, a duration, a grid point or the length.
        doc.wrote_frames = self.wrote_frames;

        // ---- the relations that need the whole document ----
        try self.finishChecks(&doc);
        return doc;
    }

    /// The rules that read the finished value rather than the tree, in
    /// the order the plan lists them. A placement's binds take the
    /// outputs the mirrored pacer manifest advertises, never a list
    /// hardcoded here.
    fn finishChecks(self: *Ctx, doc: *const Doc.Doc) Error!void {
        try checks.clipPlacement(self.diags, doc);
        try checks.laneNames(self.diags, doc);
        try checks.sceneNames(self.diags, doc);
        try checks.placeBindings(self.diags, doc, .{
            .packet = Schema.pacer_trigger_outputs.packet,
            .age = Schema.pacer_trigger_outputs.age,
        });
    }

    /// The final map: the authored `:length`, or plan 02's default — the
    /// end of the last event or clip (`contentEnd`, over the finished
    /// document) rounded UP to a bar (`defaultLength`). This pass is the
    /// only one whose diagnostics are forwarded: a defect in the tempo
    /// table is reported once, not once per derive.
    fn finalMap(self: *Ctx, doc: *const Doc.Doc) Error!TimeMap.TimeMap {
        // A conducted document's events are its ANCHOR's, so the file's
        // own end counts alongside what the document placed
        // (`Conductor.end`) — the same two terms `mapOf` and
        // `time/derive.zig` add, through the same two functions.
        const tables = timeTables(doc, self.cond);
        const content = @max(contentEnd(doc), tables.end);
        const length = doc.length orelse try defaultLength(self.gpa, tables, content, doc.end);

        var final = try self.derive(doc, length);
        defer final.diags.deinit();
        try self.diags.extend(final.diags.items());
        return final.map;
    }

    /// `TimeMap.derive` over the points `timeTables` says time `doc`:
    /// the conductor's once `conductorTables` has read them, the
    /// placeholder for a conducted document with none to read — which
    /// is also why such a document is never told it needs a point at
    /// tick 0, the defect having a conductor is precisely the answer
    /// to — and the document's own otherwise.
    fn derive(self: *Ctx, doc: *const Doc.Doc, length: i64) Error!Derived {
        const tables = timeTables(doc, self.cond);
        const res = try TimeMap.derive(
            self.gpa,
            tables.tempo,
            tables.meter,
            length,
            self.end,
            doc.frames(),
        );
        return .{ .map = res.map, .diags = res.diags };
    }

    /// A map over the meter table alone, at 120 quarter notes per
    /// minute. Enough to answer a `bar` or a `b` literal, which is all a
    /// tempo or meter point's `:at` can be (plan 03 forbids `s` and `f`
    /// there), so no frame state either.
    fn deriveMeters(self: *Ctx, meters: []const Doc.MeterPoint) Error!Derived {
        const res = try TimeMap.derive(self.gpa, &.{}, meters, 0, .hold, null);
        return .{ .map = res.map, .diags = res.diags };
    }

    // ---- the header ---------------------------------------------------

    fn readHeader(self: *Ctx, doc: *Doc.Doc, form: NodeIndex) Error!void {
        const children = self.tree.formHeader(form).children;
        if (kvNode(self.tree, children, "title")) |node| {
            doc.title = try self.text(node);
        }
        // The `:end` value's own span, or the header when the key is
        // absent: `readLength`'s convention, for the export map's fourth
        // transport point (the default is the schema's, and the header
        // is the node whose silence produced it).
        const end_span = if (kvNode(self.tree, children, "end")) |node|
            self.tree.spanOf(node)
        else
            self.tree.spanOf(form);
        doc.end_span = .{ .start = end_span.start, .end = end_span.end };
        if (self.effSymbol(form, "end")) |name| {
            doc.end = std.meta.stringToEnum(TimeMap.End, name) orelse .hold;
        }
        if (kvNode(self.tree, children, "conductor")) |node| {
            doc.conductor = try self.symbol(node);
        }
        // The `f` unit's declared rate (plan 03), read before any map is
        // derived so every derive this load makes carries it.
        doc.frame_rate = frameRateOf(self.tree, children);
        // `:length` needs the map, and the map needs the points — it is
        // read at the end of `walk`.
    }

    // ---- the two maps -------------------------------------------------

    fn readMeterPoints(self: *Ctx, forms: []const NodeIndex) Error!void {
        // Every point installs a working map of its own, and a failure
        // part-way through must not leave the last one behind.
        defer self.dropMap();
        var out: std.ArrayList(Doc.MeterPoint) = .empty;
        for (forms) |form| {
            // Each point's `:at` counts through the meters BEFORE it:
            // `32bar` under `[3 4]` is not 32 bars of `[4 4]`.
            var partial = try self.deriveMeters(out.items);
            self.setMap(partial.intoMap());

            const span = self.tree.spanOf(form);
            const tick = try self.gridTick(form) orelse continue;

            var n: u8 = 0;
            var d: u8 = 0;
            const children = self.tree.formHeader(form).children;
            if (kvNode(self.tree, children, "sig")) |node| {
                if (self.tree.tagOf(node) == .vector) {
                    const elems = self.tree.vectorElements(node);
                    if (elems.len == 2) {
                        n = narrow.orZero(u8, readNumber(self.tree, elems[0]));
                        d = narrow.orZero(u8, readNumber(self.tree, elems[1]));
                    }
                }
            }
            // A `:sig` that is not a meter still goes in: `TimeMap` is
            // the one place that says `meter_map_invalid`, and it says it
            // with this span.
            try out.append(self.arena, .{
                .tick = tick,
                .n = n,
                .d = d,
                .span = .{ .start = span.start, .end = span.end },
            });
        }
        self.meter = try out.toOwnedSlice(self.arena);
    }

    fn readTempoPoints(self: *Ctx, forms: []const NodeIndex) Error!void {
        // A tempo point's `:at` counts through the METER map, which is
        // complete by now, and never through the tempo map itself.
        var meters_only = try self.deriveMeters(self.meter);
        self.setMap(meters_only.intoMap());
        defer self.dropMap();

        var out: std.ArrayList(Doc.TempoPoint) = .empty;
        for (forms) |form| {
            const span = self.tree.spanOf(form);
            const tick = try self.gridTick(form) orelse continue;
            const children = self.tree.formHeader(form).children;

            const tempo: @FieldType(Doc.TempoPoint, "tempo") = blk: {
                if (kvNode(self.tree, children, "us")) |node| {
                    break :blk .{ .us = narrow.orZero(u32, readNumber(self.tree, node)) };
                }
                if (kvNode(self.tree, children, "qpm")) |node| {
                    break :blk .{ .qpm = readNumber(self.tree, node) orelse 0 };
                }
                // Neither key: SJON's exclusive group already said so,
                // and `TimeMap` turns the zero into `tempo_map_invalid`.
                break :blk .{ .us = 0 };
            };
            try out.append(self.arena, .{
                .tick = tick,
                .tempo = tempo,
                .span = .{ .start = span.start, .end = span.end },
            });
        }
        self.tempo = try out.toOwnedSlice(self.arena);
    }

    /// A `grid-position` `:at` — `q`, `t`, `bar` or `b`, never `s` and
    /// never `f`.
    ///
    /// The manifest already refuses both units on these two forms
    /// (`grid-position`'s `:allowed` list); each check is repeated here
    /// because this is the rule's home: seconds and frames are both
    /// counted THROUGH this map, so a position in either on the form
    /// that defines it is circular, and tempura says so in its own
    /// vocabulary too.
    fn gridTick(self: *Ctx, form: NodeIndex) Error!?i64 {
        const children = self.tree.formHeader(form).children;
        const node = kvNode(self.tree, children, "at") orelse return null;
        if (literalOf(self.tree, node)) |lit| {
            if (lit.unit == .f) self.wrote_frames = true;
            if (lit.unit == .s) {
                try self.emit(
                    .unit_required,
                    self.tree.spanOf(node),
                    "a tempo or meter point is never placed in seconds: seconds are what this " ++
                        "map defines",
                    .{},
                );
                return null;
            }
            if (lit.unit == .f) {
                try self.emit(
                    .unit_required,
                    self.tree.spanOf(node),
                    "a tempo or meter point is never placed in frames: frames are counted " ++
                        "through the tempo map, which these forms define",
                    .{},
                );
                return null;
            }
        }
        return self.resolve(node);
    }

    // ---- anchors ------------------------------------------------------

    fn readAnchors(self: *Ctx, forms: []const NodeIndex, dumps: []const u32) Error![]Doc.Anchor {
        var out: std.ArrayList(Doc.Anchor) = .empty;
        for (forms, dumps) |form, dump_count| {
            const children = self.tree.formHeader(form).children;
            const span = self.tree.spanOf(form);

            const id_node = kvNode(self.tree, children, "id") orelse continue;
            const id = try self.symbol(id_node);
            const kind_name = if (kvNode(self.tree, children, "kind")) |n|
                if (self.tree.tagOf(n) == .symbol) self.tree.symbolText(n) else ""
            else
                "";
            const file = if (kvNode(self.tree, children, "file")) |n| try self.text(n) else "";
            // `:size` is a USER number and the schema's bounds are not a
            // cast's: `1e30` has no `u64` to be truncated to, and an
            // `@intFromFloat` past the range is a panic on user input
            // (the root contract forbids one). Saturating instead — the
            // bridges' rule, `narrow.saturate`, as `bridge_it` reads the
            // same key off an `(it/source …)` — so an impossible `:size`
            // cannot match the file's length and comes back as
            // `anchor_mismatch` with a span.
            const size: ?u64 = if (kvNode(self.tree, children, "size")) |n|
                if (readNumber(self.tree, n)) |v| narrow.saturate(u64, v, 0) else null
            else
                null;
            const sha_src: ?[]const u8 = if (kvNode(self.tree, children, "sha256")) |n|
                try self.text(n)
            else
                null;

            var anchor: Doc.Anchor = .{
                .id = id,
                .kind = std.meta.stringToEnum(Doc.AnchorKind, kind_name) orelse .smf,
                .file = file,
                .size = size,
                .sha256 = if (sha_src) |t| Resolver.parseDigest(t) else null,
                .sha256_src = sha_src,
                .inline_dump = dump_count > 0,
                .resolved = false,
                .span = .{ .start = span.start, .end = span.end },
            };
            try checks.anchorBytes(self.diags, &anchor, self.resolver);
            try out.append(self.arena, anchor);
        }
        return out.toOwnedSlice(self.arena);
    }

    // ---- the inline tiers ---------------------------------------------

    /// Read each inline dump into its tier, paired with the anchor it
    /// follows (plan 02, "(anchor …)": the pairing is positional).
    ///
    /// Both bridges take a TREE and hand back a value with its own
    /// report, which is forwarded here with the document's spans intact
    /// — the dump was validated as part of this document, so its spans
    /// already are document coordinates.
    fn readTiers(
        self: *Ctx,
        doc: *Doc.Doc,
        dumps: []const Dump,
        dump_roots: []const NodeIndex,
        anchor_forms: []const NodeIndex,
    ) Error!void {
        var midi: std.ArrayList(Doc.SmfTier) = .empty;
        var it: std.ArrayList(Doc.ItTier) = .empty;
        // A tier owns a GPA-backed arena of its own, which the document's
        // arena would not free: on the one failure a walk has, the tiers
        // read so far are released here.
        errdefer {
            for (midi.items) |*t| t.sequence.deinit();
            for (it.items) |*t| t.module.deinit();
        }

        for (dumps) |dump| {
            if (dump.anchor >= anchor_forms.len) continue;
            const anchor_form = anchor_forms[dump.anchor];
            const anchor_id = if (kvNode(
                self.tree,
                self.tree.formHeader(anchor_form).children,
                "id",
            )) |n|
                try self.symbol(n)
            else
                continue;
            const roots = dump_roots[dump.start..][0..dump.len];
            // Once per dump, before either bridge runs: the anchor's own
            // claim about its file is checked whether or not this tier
            // has offsets to honour against it.
            const anchor_bytes = try self.verifiedAnchorBytes(doc, anchor_id);

            switch (dump.kind) {
                .smf => {
                    var read = try bridge_smf.formsToSequence(self.gpa, self.tree, roots);
                    defer read.diags.deinit();
                    errdefer read.sequence.deinit();
                    try self.diags.extend(read.diags.items());
                    try midi.append(
                        self.arena,
                        .{ .anchor = anchor_id, .sequence = read.sequence },
                    );
                },
                .it => {
                    var read = try bridge_it.formsToModule(
                        self.gpa,
                        self.tree,
                        roots,
                        anchor_bytes,
                    );
                    defer read.diags.deinit();
                    errdefer read.module.deinit();
                    try self.diags.extend(read.diags.items());
                    try self.sourceAgrees(doc, anchor_id, read.source);
                    try it.append(self.arena, .{ .anchor = anchor_id, .module = read.module });
                },
            }
        }

        doc.midi = try midi.toOwnedSlice(self.arena);
        doc.it = try it.toOwnedSlice(self.arena);
    }

    /// The anchor's bytes, VERIFIED, or null — and a diagnostic at the
    /// anchor's span whenever they could not be.
    ///
    /// `checks.anchorBytes` deliberately leaves an anchor whose dump is
    /// INLINE alone, on the reading that such a dump "carries its own
    /// bytes and asks nothing of a filesystem". That is true of a
    /// `(midi/smf …)`, whose every byte is in the document, and false of
    /// an `(it/module …)`, which keeps each opaque body as a `(bin :at
    /// :len)` into the anchor's file (it 03, "The anchor": an offset "is
    /// only meaningful against this exact file"). Plan 02 admits no
    /// difference — `:size` and `:sha256` are "verified before any
    /// `(bin …)` or bound lane is honoured (`anchor_mismatch`, never a
    /// silent re-read)" — so an inline anchor is verified HERE, once, for
    /// either tier, and what could not be verified is said out loud
    /// rather than silently dropped.
    ///
    /// The one silence left is plan 02's own: with no resolver nothing
    /// was asked of anybody, so nothing is reported and no offset is
    /// honoured either.
    fn verifiedAnchorBytes(self: *Ctx, doc: *Doc.Doc, id: Doc.AnchorId) Error!?[]const u8 {
        var anchor: *Doc.Anchor = for (doc.anchors) |*a| {
            if (std.mem.eql(u8, a.id, id)) break a;
        } else return null;
        const r = self.resolver orelse return null;

        const bytes = r.read(anchor.file) orelse {
            try self.diags.add(
                .anchor_unavailable,
                .err,
                anchor.span,
                "no resolver could read \"{s}\", so this dump's offsets name nothing",
                .{anchor.file},
            );
            return null;
        };
        const size = anchor.size orelse {
            try self.diags.add(
                .anchor_mismatch,
                .err,
                anchor.span,
                "\"{s}\" was read, and this anchor declares no :size to check it against",
                .{anchor.file},
            );
            return null;
        };
        const digest = anchor.sha256 orelse {
            try self.diags.add(
                .anchor_mismatch,
                .err,
                anchor.span,
                "\"{s}\" was read, and this anchor declares no readable :sha256 to check it " ++
                    "against",
                .{anchor.file},
            );
            return null;
        };
        if (!Resolver.verify(bytes, size, digest)) {
            try self.diags.add(
                .anchor_mismatch,
                .err,
                anchor.span,
                "\"{s}\" is {d} bytes and does not match the declared :size {d} / :sha256; this " ++
                    "dump's offsets name a file that has changed",
                .{ anchor.file, bytes.len, size },
            );
            return null;
        }
        anchor.resolved = true;
        return bytes;
    }

    /// A hosted `(it/source …)` inside an inline module "is accepted when
    /// it agrees with the anchor and `anchor_conflict` when it does not"
    /// (plan 02, "(anchor …)"). Only the fields BOTH state are compared:
    /// a dump that omits one claims nothing about it.
    fn sourceAgrees(
        self: *Ctx,
        doc: *const Doc.Doc,
        id: Doc.AnchorId,
        source: ?bridge_it.Source,
    ) Error!void {
        const said = source orelse return;
        const anchor = doc.anchorById(id) orelse return;

        const disagreement: ?[]const u8 = blk: {
            if (said.file.len > 0 and anchor.file.len > 0 and
                !std.mem.eql(u8, said.file, anchor.file)) break :blk "file";
            if (said.size != null and anchor.size != null and
                said.size.? != anchor.size.?) break :blk "size";
            if (said.sha256) |a| if (anchor.sha256_src) |b| {
                if (!std.mem.eql(u8, a, b)) break :blk "sha256";
            };
            break :blk null;
        };
        if (disagreement) |what| try self.diags.add(
            .anchor_conflict,
            .err,
            said.span,
            "this module's own (source …) names a different :{s} than the (anchor :id {s} …) it " ++
                "is paired with",
            .{ what, id },
        );
    }

    // ---- the conductor ------------------------------------------------

    /// Build the conductor's tempo and meter tables out of the tier the
    /// `(timeline :conductor …)` names (plan 03, "Three conductors",
    /// rules 2 and 3).
    ///
    /// The tier is read when the anchor carries one, and the anchor's
    /// own VERIFIED BYTES are read when it conducts by reference — one
    /// owner, `conductorOf`, for both, because plan 03's rules draw no
    /// line there. Only a conductor nobody could produce at all keeps
    /// the placeholder, and that is an error rather than a silence.
    fn conductorTables(self: *Ctx, doc: *Doc.Doc) Error!void {
        const id = self.conductor orelse return;
        const anchor = doc.anchorById(id) orelse return;

        // A by-reference conductor's file, copied onto the DOCUMENT so
        // the layers above answer with this same one (`Doc`'s
        // `conductor_bytes`). `resolved` is the verdict `readAnchors`
        // already reached through `checks.anchorBytes`, so nothing is
        // verified twice and nothing is reported twice.
        var candidate: ?[]const u8 = null;
        if (!anchor.inline_dump and anchor.resolved) {
            if (self.resolver) |r| candidate = r.read(anchor.file);
        }

        var built: Conductor = (try conductorOf(self.gpa, doc, id, candidate)) orelse {
            // No conductor: the placeholder stays, and says so. Plan 03
            // makes no inline/by-reference distinction, so a conducted
            // document whose file is not here — or is here and is not a
            // file of that kind — is not merely an unresolved anchor:
            // every position it answers is 120 quarter notes per minute
            // in [4 4], and a score exported from it is wrong rather
            // than approximate.
            //
            // The two cases are told apart because the remedies differ:
            // a file that is absent is `tempura inline`'s business, and
            // a file that does not read is the wrong file.
            if (candidate == null) try self.diags.add(
                .anchor_unavailable,
                .err,
                anchor.span,
                "the anchor '{s}' conducts this document and its file ({s}) is not here, so " ++
                    "every position is the placeholder's 120 quarter notes per minute in [4 4]: " ++
                    "inline the tier (`tempura inline`) or hand the host the file",
                .{ id, anchor.file },
            ) else try self.diags.add(
                .anchor_unavailable,
                .err,
                anchor.span,
                "the anchor '{s}' conducts this document and its file ({s}) verifies but is not " ++
                    "a readable {t}, so every position is the placeholder's 120 quarter notes " ++
                    "per minute in [4 4]: `tempura inspect` says what those bytes are",
                .{ id, anchor.file, anchor.kind },
            );
            return;
        };
        defer built.deinit();
        // The bytes really do conduct, so they travel with the document:
        // `mapOf` and `time/derive.conduct` build these same tables off
        // them with no resolver of their own, and
        // `conductedPlaceholder` is then a field test rather than a
        // second read.
        if (candidate) |bytes| doc.conductor_bytes = try self.arena.dupe(u8, bytes);

        try self.diags.extend(built.diags.items());
        // Into the DOCUMENT's arena: the tables outlive the derivation
        // that made them, because every position in the document
        // resolves against them.
        self.cond = .{
            .tempo = try self.arena.dupe(Doc.TempoPoint, built.tempo),
            .meter = try self.arena.dupe(Doc.MeterPoint, built.meter),
            .end = built.end,
        };
    }

    // ---- sections and cues --------------------------------------------

    /// Every `(section …)`, read but not settled: what its two edges are
    /// written as, for `settleLandmarks`.
    fn readSections(self: *Ctx, forms: []const NodeIndex) Error![]SectionRead {
        var out: std.ArrayList(SectionRead) = .empty;
        errdefer out.deinit(self.gpa);
        for (forms) |form| {
            if (try self.readSection(form)) |read| try out.append(self.gpa, read);
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// One `(section …)`. A literal `:at` resolves here, as it always
    /// has, and so does a LITERAL start's `:dur`; a relation is only read,
    /// for `settleLandmarks`. Whatever cannot be read leaves the form
    /// `dropped`, its complaint made — by the manifest or by the reader —
    /// and it still names a landmark, so a relation waiting on it is told
    /// that it never settled.
    fn readSection(self: *Ctx, form: NodeIndex) Error!?SectionRead {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const name_node = kvNode(tree, children, "name") orelse return null;
        const at_node = kvNode(tree, children, "at") orelse return null;
        const dur_node = kvNode(tree, children, "dur");
        const until_node = kvNode(tree, children, "until");
        const name = try self.symbol(name_node);
        var read: SectionRead = .{ .def = .{
            .name = name,
            .span = diagSpan(tree, form),
            .start = .refused,
            .end = .refused,
        } };
        // The manifest's exclusive group: exactly one of the two.
        if (dur_node == null and until_node == null) return read;

        const start = (try self.readEdge(at_node)) orelse return read;
        read.def.start = start.def;
        if (dur_node) |node| {
            read.def.end = .{ .dur = (try self.readDur(node, start)) orelse return read };
        } else {
            const end = (try self.readEdge(until_node.?)) orelse return read;
            read.def.end = end.def;
            read.until_lit = end.lit;
        }
        read.dropped = false;
        return read;
    }

    /// A section's `:dur` with its start read. A literal start measures it
    /// here and now, as it always has; a relation's is measured once the
    /// relation has settled (`keepSections`), so this only keeps the
    /// literal until then.
    fn readDur(self: *Ctx, node: NodeIndex, start: EdgeRead) Error!?Relations.Duration {
        const lit = literalOf(self.tree, node) orelse {
            _ = try self.duration(node, 0);
            return null;
        };
        var dur: Relations.Duration = .{ .lit = lit, .ticks = null };
        if (start.def == .tick) {
            dur.ticks = (try self.duration(node, start.def.tick.at)) orelse return null;
        }
        return dur;
    }

    /// Every `(cue …)`, read but not settled, the way sections are.
    fn readCues(self: *Ctx, forms: []const NodeIndex) Error![]CueRead {
        var out: std.ArrayList(CueRead) = .empty;
        errdefer out.deinit(self.gpa);
        for (forms) |form| {
            if (try self.readCue(form)) |read| try out.append(self.gpa, read);
        }
        return out.toOwnedSlice(self.gpa);
    }

    /// One `(cue …)`: its label, the `:id` a relation lands on when it has
    /// one, and its position.
    fn readCue(self: *Ctx, form: NodeIndex) Error!?CueRead {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const name_node = kvNode(tree, children, "name") orelse return null;
        const at_node = kvNode(tree, children, "at") orelse return null;
        var read: CueRead = .{
            .name = try self.text(name_node),
            .id = null,
            .def = .{ .id = null, .span = diagSpan(tree, form), .at = .refused },
        };
        if (kvNode(tree, children, "id")) |node| {
            // An `:id` is a symbol. Anything else — the manifest has said
            // what — names nothing.
            read.id = try self.symbol(node);
            if (read.id.?.len == 0) read.id = null;
            read.def.id = read.id;
        }
        read.def.at = ((try self.readEdge(at_node)) orelse return read).def;
        read.dropped = false;
        return read;
    }

    /// The one resolution of the document: every landmark's definition
    /// handed to `Relations.resolve` TOGETHER, so nothing depends on the
    /// order they were declared in, and what could not settle is said
    /// there. What settled goes on the document. The result is the
    /// walk's to keep until its end: the lanes land on its tables.
    fn settleLandmarks(
        self: *Ctx,
        doc: *Doc.Doc,
        sections: []const SectionRead,
        cues: []const CueRead,
    ) Error!Relations.Result {
        const sec_defs = try self.gpa.alloc(Relations.SectionDef, sections.len);
        defer self.gpa.free(sec_defs);
        for (sections, sec_defs) |read, *def| def.* = read.def;
        const cue_defs = try self.gpa.alloc(Relations.CueDef, cues.len);
        defer self.gpa.free(cue_defs);
        for (cues, cue_defs) |read, *def| def.* = read.def;

        var settled = try Relations.resolve(self.gpa, &self.map, .{
            .sections = sec_defs,
            .cues = cue_defs,
        }, self.diags);
        errdefer settled.deinit();
        doc.sections = try self.keepSections(sections, settled.tables.sections);
        doc.cues = try self.keepCues(cues, settled.tables.cues);
        return settled;
    }

    /// The sections that settled, as the document keeps them. A start
    /// that did not settle takes its section with it — the resolver has
    /// said why, or the manifest has — and so does an end, with one
    /// exception: a section that closed before it opens stays, empty.
    fn keepSections(
        self: *Ctx,
        reads: []const SectionRead,
        marks: []const Relations.SectionMark,
    ) Error![]Doc.Section {
        var out: std.ArrayList(Doc.Section) = .empty;
        errdefer out.deinit(self.arena);
        for (reads, marks) |read, mark| {
            if (read.dropped or !mark.start.resolved()) continue;
            if (read.dur_node) |node| {
                // A relation's `:dur`, measured now the start is a tick —
                // through the reader every `:dur` goes through, so an
                // unmeasurable one makes the same complaint here.
                _ = (try self.duration(node, mark.start.tick)) orelse continue;
            }
            const empty = mark.end.failure != null;
            if (empty and mark.end.failure != .reversed) continue;
            try out.append(self.arena, .{
                .name = read.def.name,
                .at = mark.start.tick,
                .dur = if (empty) 0 else mark.end.tick - mark.start.tick,
                .at_rel = switch (read.def.start) {
                    .rel => |rel| rel,
                    else => null,
                },
                .until = untilOf(read),
                .span = read.def.span,
            });
        }
        return out.toOwnedSlice(self.arena);
    }

    /// The cues that settled, as the document keeps them.
    fn keepCues(
        self: *Ctx,
        reads: []const CueRead,
        marks: []const Relations.CueMark,
    ) Error![]Doc.Cue {
        var out: std.ArrayList(Doc.Cue) = .empty;
        errdefer out.deinit(self.arena);
        for (reads, marks) |read, mark| {
            if (read.dropped or !mark.at.resolved()) continue;
            try out.append(self.arena, .{
                .name = read.name,
                .at = mark.at.tick,
                .id = read.id,
                .at_rel = switch (read.def.at) {
                    .rel => |rel| rel,
                    else => null,
                },
                .span = read.def.span,
            });
        }
        return out.toOwnedSlice(self.arena);
    }

    // ---- lanes --------------------------------------------------------

    fn readLanes(self: *Ctx, forms: []const NodeIndex, doc: *const Doc.Doc) Error![]Doc.Lane {
        var out: std.ArrayList(Doc.Lane) = .empty;
        for (forms) |form| {
            try out.append(self.arena, try self.readLane(form, doc));
        }
        return out.toOwnedSlice(self.arena);
    }

    /// One `(lane …)`. `doc` is the document the lane's `:from` joins
    /// against, and `null` marks a lane INSIDE A PHRASE — the difference
    /// plan 02 draws: a phrase's lanes carry content only, so `:from`
    /// there is `phrase_lane_bound`, a `(clip …)` inside one is
    /// `clip_nested`, and `:target` is ignored because the placing
    /// lane's target applies.
    fn readLane(self: *Ctx, form: NodeIndex, doc: ?*const Doc.Doc) Error!Doc.Lane {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const in_phrase = doc == null;

        const name = if (kvNode(tree, children, "name")) |n| try self.symbol(n) else "";
        const kind: Doc.LaneKind = if (self.effSymbol(form, "kind")) |k|
            std.meta.stringToEnum(Doc.LaneKind, k) orelse .notes
        else
            .notes;
        const target = if (in_phrase)
            name
        else if (kvNode(tree, children, "target")) |n|
            try self.symbol(n)
        else
            name;

        var lane: Doc.Lane = .{
            .name = name,
            .kind = kind,
            .target = target,
            .range = null,
            .binding = null,
            .notes = &.{},
            .keyframes = &.{},
            .clips = &.{},
            .query_src = null,
            .expr_src = null,
            .span = .{ .start = span.start, .end = span.end },
        };
        switch (kind) {
            .curve => lane.range = rangeOf(tree, children),
            .query => if (kvNode(tree, children, "query")) |node| {
                lane.query_src = try self.slice(node);
            },
            .formula => if (kvNode(tree, children, "expr")) |node| {
                try self.readExpr(node, in_phrase, &lane);
            },
            .notes, .events => {},
        }

        // ---- the binding ----
        const from = kvNode(tree, children, "from");
        lane.binding = try self.laneBinding(form, from, kind, doc);

        // ---- a native curve lane's own controller ----
        // `:cc` without `:from` is the controller a `.mid` build renders
        // the keyframes onto (plan 08: "`--cc` or the lane's `:cc`");
        // bound, the same key is the address inside the binding above.
        if (kind == .curve and from == null) lane.cc = ccAddress(tree, children);

        // ---- the children ----
        const content = try self.laneContent(children, in_phrase, kind);
        try self.checkBoundContent(content.forms, from, in_phrase, span);
        lane.notes = content.notes;
        lane.keyframes = content.keyframes;
        lane.clips = content.clips;
        lane.events = content.events;
        try self.checkEventsHome(in_phrase, kind, span, name);

        try checks.noteOverlap(self.diags, &lane);
        return lane;
    }

    /// A lane that reads its content from an anchor has no content here
    /// (`bound_lane_has_content`), a phrase's lanes included.
    fn checkBoundContent(
        self: *Ctx,
        forms: usize,
        from: ?NodeIndex,
        in_phrase: bool,
        span: Ast.Span,
    ) Error!void {
        if (forms == 0 or from == null or in_phrase) return;
        try self.emit(
            .bound_lane_has_content,
            span,
            "this lane reads its content from an anchor, and content has one home",
            .{},
        );
    }

    /// An events lane writes through the target a placement binds it to;
    /// at the timeline's root it has none (`events_lane_unplaced`).
    fn checkEventsHome(
        self: *Ctx,
        in_phrase: bool,
        kind: Doc.LaneKind,
        span: Ast.Span,
        name: []const u8,
    ) Error!void {
        if (in_phrase or kind != .events) return;
        try self.emit(
            .events_lane_unplaced,
            span,
            "the events lane '{s}' is at the timeline's root; point events write through " ++
                "the target a (place …) binds them to, so this lane writes nothing",
            .{name},
        );
    }

    // ---- origins: landmarks named inside a formula lane's :expr --------
    //
    // `:expr` is a walk-opaque SLOT: SJON's validator and lowering pass
    // never descend into it, so the tree reports every nested form
    // exactly as written (head, namespace, children order) and SJON
    // resolves no cross-reference there. That makes reading an origin
    // this loader's job, and makes a dangling name this loader's to say
    // (`reference_dangling`) rather than SJON's `not_cross_ref`.

    /// A formula lane's `:expr`: the expression's verbatim text and where
    /// it sits in the document, then the origins it names, in the order
    /// the forms appear in it, each already landed on the settled
    /// landmarks. A form that does not read, whose landmark is dangling, or
    /// whose window does not open is dropped with its own diagnostic, and
    /// `origins_dropped` then says the expression still carries a form.
    fn readExpr(self: *Ctx, expr: NodeIndex, in_phrase: bool, lane: *Doc.Lane) Error!void {
        lane.expr_span = diagSpan(self.tree, expr);
        lane.expr_src = try self.slice(expr);

        var forms: std.ArrayList(NodeIndex) = .empty;
        defer forms.deinit(self.gpa);
        try self.collectOriginForms(&forms, expr);

        var out: std.ArrayList(Doc.Origin) = .empty;
        errdefer out.deinit(self.arena);
        for (forms.items) |form| {
            if (try self.readOrigin(form, in_phrase)) |origin| {
                try out.append(self.arena, origin);
            }
        }
        lane.origins_dropped = out.items.len != forms.items.len;
        lane.origins = try out.toOwnedSlice(self.arena);
    }

    /// The `(since …)` / `(progress …)` forms anywhere in an expression,
    /// in pre-order — the order the expression reads. Iterative: an
    /// explicit stack, so an arbitrarily deep expression costs heap and
    /// never call frames. An origin form's interior is not walked: its
    /// arguments are relations, never another origin.
    fn collectOriginForms(
        self: *Ctx,
        out: *std.ArrayList(NodeIndex),
        expr: NodeIndex,
    ) Error!void {
        const tree = self.tree;
        var stack: std.ArrayList(NodeIndex) = .empty;
        defer stack.deinit(self.gpa);
        try stack.append(self.gpa, expr);
        while (stack.pop()) |node| {
            switch (tree.tagOf(node)) {
                .form => {
                    const hdr = tree.formHeader(node);
                    if (nsIs(hdr.namespace, "tempura") and originKind(hdr.head) != null) {
                        try out.append(self.gpa, node);
                        continue;
                    }
                    var i = hdr.children.len;
                    while (i > 0) {
                        i -= 1;
                        try self.pushExprNode(&stack, hdr.children[i]);
                    }
                },
                // A keyword argument's value and a vector element are
                // expression nodes too: `(foo :bar (since …))` and
                // `(foo [(since …)])` name what a bare child does.
                .kvpair => try self.pushExprNode(&stack, tree.kvpairHeader(node).value),
                .vector => {
                    const elems = tree.vectorElements(node);
                    var i = elems.len;
                    while (i > 0) {
                        i -= 1;
                        try self.pushExprNode(&stack, elems[i]);
                    }
                },
                else => {},
            }
        }
    }

    /// One node on the walk's stack.
    fn pushExprNode(
        self: *Ctx,
        stack: *std.ArrayList(NodeIndex),
        node: NodeIndex,
    ) Error!void {
        try stack.append(self.gpa, node);
    }

    /// One origin form, parsed and landed; null with its diagnostic when
    /// it does not read or cannot land.
    fn readOrigin(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Origin {
        const tree = self.tree;
        const hdr = tree.formHeader(form);
        const span = diagSpan(tree, form);
        const kind = originKind(hdr.head) orelse return null;
        return switch (kind) {
            .since => self.readSince(hdr.children, span, in_phrase),
            .progress => self.readProgress(hdr.children, span, in_phrase),
        };
    }

    /// `(since <relation>)`.
    fn readSince(
        self: *Ctx,
        children: []const NodeIndex,
        span: Diag.Span,
        in_phrase: bool,
    ) Error!?Doc.Origin {
        if (children.len != 1 or self.tree.tagOf(children[0]) != .form) {
            return self.refuseOrigin(span, .since);
        }
        const rel = (try self.readRelation(children[0], in_phrase)) orelse return null;
        if (!try self.originDeclared(rel)) return null;
        const landed = (try Relations.land(
            self.gpa,
            self.tables.?,
            &self.map,
            rel,
            self.diags,
        )) orelse return null;
        return .{ .kind = .since, .span = span, .from = rel, .from_tick = landed.tick };
    }

    /// `(progress <relation> <relation> :outside clamp|extend)`.
    fn readProgress(
        self: *Ctx,
        children: []const NodeIndex,
        span: Diag.Span,
        in_phrase: bool,
    ) Error!?Doc.Origin {
        const tree = self.tree;
        if (children.len != 3) return self.refuseOrigin(span, .progress);
        if (tree.tagOf(children[0]) != .form or tree.tagOf(children[1]) != .form)
            return self.refuseOrigin(span, .progress);
        if (tree.tagOf(children[2]) != .kvpair) return self.refuseOrigin(span, .progress);
        const kw = tree.kvpairHeader(children[2]);
        if (!std.mem.eql(u8, kw.key, "outside")) return self.refuseOrigin(span, .progress);
        if (tree.tagOf(kw.value) != .symbol) return self.refuseOrigin(span, .progress);
        const outside = std.meta.stringToEnum(
            Doc.Origin.Outside,
            tree.symbolText(kw.value),
        ) orelse return self.refuseOrigin(span, .progress);

        const from = (try self.readRelation(children[0], in_phrase)) orelse return null;
        const until = (try self.readRelation(children[1], in_phrase)) orelse return null;
        // Each name is checked before either lands, so a dangling end is
        // this loader's diagnostic and `land` is never asked to answer a
        // name no form declares in silence.
        if (!try self.originDeclared(from)) return null;
        if (!try self.originDeclared(until)) return null;
        const first = (try Relations.land(
            self.gpa,
            self.tables.?,
            &self.map,
            from,
            self.diags,
        )) orelse return null;
        const last = (try Relations.land(
            self.gpa,
            self.tables.?,
            &self.map,
            until,
            self.diags,
        )) orelse return null;
        if (last.tick <= first.tick) {
            try self.diags.add(
                .origin_span,
                .err,
                span,
                "progress needs a window that opens before it closes",
                .{},
            );
            return null;
        }
        return .{
            .kind = .progress,
            .span = span,
            .from = from,
            .until = until,
            .outside = outside,
            .from_tick = first.tick,
            .until_tick = last.tick,
        };
    }

    /// `origin_invalid` at an origin form that is not one.
    fn refuseOrigin(
        self: *Ctx,
        span: Diag.Span,
        kind: Doc.Origin.Kind,
    ) Error!?Doc.Origin {
        switch (kind) {
            .since => try self.diags.add(
                .origin_invalid,
                .err,
                span,
                "a since origin is exactly one relation, as in (since (start chorus))",
                .{},
            ),
            .progress => try self.diags.add(
                .origin_invalid,
                .err,
                span,
                "a progress origin is two relations and one :outside of clamp or extend, " ++
                    "as in (progress (start close) (end close) :outside clamp)",
                .{},
            ),
        }
        return null;
    }

    /// Whether the settled landmark tables declare the landmark an origin
    /// names. SJON resolves no cross-reference inside a walk-opaque
    /// `:expr`, so a name nothing declares is said here, at the target
    /// token — the slot a position relation's `not_cross_ref` would have
    /// pointed at.
    fn originDeclared(self: *Ctx, rel: Doc.Relation) Error!bool {
        const declared = if (rel.edge == .at_cue)
            self.tables.?.cue(rel.target) != null
        else
            self.tables.?.section(rel.target) != null;
        if (declared) return true;
        if (rel.edge == .at_cue) {
            try self.diags.add(
                .reference_dangling,
                .err,
                rel.target_span,
                "names {s}, which no cue declares",
                .{rel.target},
            );
        } else {
            try self.diags.add(
                .reference_dangling,
                .err,
                rel.target_span,
                "names {s}, which no section declares",
                .{rel.target},
            );
        }
        return false;
    }

    /// A lane's `:from` as its binding, or null with the reason said: a
    /// phrase's lane cannot bind (`phrase_lane_bound`), a computed lane
    /// cannot (`bound_kind_invalid`), and an address the anchor's kind
    /// does not admit is `readBinding`'s `address_invalid`. With no
    /// `:from`, the one address key a NATIVE lane may carry is checked
    /// instead: its `:ch` is one channel, never a set. `doc` is null
    /// inside a phrase, as `readLane` has it.
    fn laneBinding(
        self: *Ctx,
        form: NodeIndex,
        from: ?NodeIndex,
        kind: Doc.LaneKind,
        doc: ?*const Doc.Doc,
    ) Error!?Doc.Binding {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        if (from) |node| {
            const d = doc orelse {
                try self.emit(
                    .phrase_lane_bound,
                    span,
                    "a phrase's lanes carry content only; " ++
                        ":from belongs on the lane that places the phrase",
                    .{},
                );
                return null;
            };
            if (kind == .query or kind == .formula) {
                try self.emit(
                    .bound_kind_invalid,
                    span,
                    "a {t} lane computes its content and cannot read it from an anchor",
                    .{kind},
                );
                return null;
            }
            return self.readBinding(form, node, kind, d);
        }
        // A NATIVE lane's `:ch` is the one channel its notes default to
        // (the manifest's own description of `note`'s `:ch`), and a set
        // is not a default: a note sounds on one channel. The vector
        // spelling belongs to a bound lane alone — it is what a dump
        // writes for a lane that was rendered on several channels — and
        // the manifest, which types the key once for both shapes of
        // lane, cannot say so.
        const ch = kvNode(tree, children, "ch") orelse return null;
        if (tree.tagOf(ch) == .vector) try self.emit(
            .address_invalid,
            span,
            "a native lane's :ch is one channel, the default its notes take; " ++
                ":ch {s} names a set, which only a lane bound with :from reads",
            .{try self.slice(ch)},
        );
        return null;
    }

    /// What a lane's child forms hold. `forms` counts every child FORM,
    /// read or not, because that count — not what survived reading — is
    /// what `bound_lane_has_content` is about.
    const LaneContent = struct {
        notes: []Doc.Note,
        keyframes: []Doc.Keyframe,
        clips: []Doc.Clip,
        events: []Doc.Event,
        forms: usize,
    };

    /// What a lane's child forms hold, and whether any disagreed with the
    /// lane's `:kind` (`lane_children_mixed`). An `events` lane holds only
    /// `(event …)` children and no other kind holds one — a rule the
    /// manifest cannot state, because it types every child one at a time
    /// without knowing its siblings. The FIRST offending child is named,
    /// once: a lane with three wrong children is one diagnosis.
    fn laneContent(
        self: *Ctx,
        children: []const NodeIndex,
        in_phrase: bool,
        kind: Doc.LaneKind,
    ) Error!LaneContent {
        const tree = self.tree;
        var notes: std.ArrayList(Doc.Note) = .empty;
        var keyframes: std.ArrayList(Doc.Keyframe) = .empty;
        var clips: std.ArrayList(Doc.Clip) = .empty;
        var events: std.ArrayList(Doc.Event) = .empty;
        var forms: usize = 0;
        var mixed_said = false;
        for (children) |child| {
            if (tree.tagOf(child) != .form) continue;
            const head = tree.formHeader(child).head;
            forms += 1;
            if (std.mem.eql(u8, head, "event")) {
                if (!mixed_said and kind != .events) {
                    mixed_said = true;
                    try self.emit(
                        .lane_children_mixed,
                        tree.spanOf(child),
                        "an event is content only an events lane holds, and this is a {t} lane",
                        .{kind},
                    );
                }
                if (try self.readEvent(child, in_phrase)) |e| try events.append(self.arena, e);
            } else if (std.mem.eql(u8, head, "note")) {
                if (!mixed_said and kind == .events) mixed_said = try self.mixedChild(child, head);
                if (try self.readNote(child, in_phrase)) |n| try notes.append(self.arena, n);
            } else if (std.mem.eql(u8, head, "keyframe")) {
                if (!mixed_said and kind == .events) mixed_said = try self.mixedChild(child, head);
                if (try self.readKeyframe(child, in_phrase)) |k| {
                    try keyframes.append(self.arena, k);
                }
            } else if (std.mem.eql(u8, head, "clip")) {
                if (!mixed_said and kind == .events) mixed_said = try self.mixedChild(child, head);
                if (in_phrase) {
                    try self.emit(
                        .clip_nested,
                        tree.spanOf(child),
                        "a phrase's lane places nothing: " ++
                            "a clip inside one would nest a phrase in a phrase",
                        .{},
                    );
                } else if (try self.readClip(child, in_phrase)) |c| {
                    try clips.append(self.arena, c);
                }
            }
        }
        return .{
            .notes = try notes.toOwnedSlice(self.arena),
            .keyframes = try keyframes.toOwnedSlice(self.arena),
            .clips = try clips.toOwnedSlice(self.arena),
            .events = try events.toOwnedSlice(self.arena),
            .forms = forms,
        };
    }

    /// `lane_children_mixed` for a non-event child of an `events` lane.
    /// Answers true, so the caller's one-per-lane latch is set.
    fn mixedChild(self: *Ctx, child: NodeIndex, head: []const u8) Error!bool {
        try self.emit(
            .lane_children_mixed,
            self.tree.spanOf(child),
            "an events lane holds only (event …) children, and this one is a {s}",
            .{head},
        );
        return true;
    }

    /// The address keys against the anchor's KIND (plan 02,
    /// `address_invalid`) — the one thing the schema cannot see, because
    /// it validates the lane and the anchor one at a time. An anchor no
    /// form declares is SJON's `not_cross_ref` and nothing is added.
    fn readBinding(
        self: *Ctx,
        form: NodeIndex,
        from: NodeIndex,
        lane_kind: Doc.LaneKind,
        doc: *const Doc.Doc,
    ) Error!?Doc.Binding {
        const id = try self.symbol(from);
        const anchor = doc.anchorById(id) orelse return null;
        return switch (anchor.kind) {
            .smf => self.smfBinding(form, anchor, lane_kind),
            .it => self.itBinding(form, anchor, lane_kind),
        };
    }

    /// A binding to a Standard MIDI File: `:track` and `:ch`, a `:key`
    /// for a drum lane, and for a curve lane exactly one of the four
    /// surfaces.
    fn smfBinding(
        self: *Ctx,
        form: NodeIndex,
        anchor: *const Doc.Anchor,
        lane_kind: Doc.LaneKind,
    ) Error!?Doc.Binding {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const id = anchor.id;
        if (try self.foreignKeys(
            children,
            span,
            id,
            &.{ "channel", "column", "fx" },
            ":{s} addresses an Impulse Tracker module, and \"{s}\" is a Standard MIDI File",
        )) return null;
        const track_node = kvNode(tree, children, "track");
        const ch_node = kvNode(tree, children, "ch");
        if (track_node == null or ch_node == null) {
            try self.emit(
                .address_invalid,
                span,
                "a lane bound to the SMF anchor \"{s}\" names :track and :ch",
                .{id},
            );
            return null;
        }
        const curve = smfSurface(tree, children);
        // The manifest's exclusive group is AT-MOST-ONE by design,
        // because a native curve lane carries keyframes and addresses
        // nothing. The at-least-one half only holds once the lane is
        // bound and the anchor's kind is known, which is two forms and
        // therefore host-side: a bound SMF curve lane reads exactly one
        // of the four surfaces on its channel, and a lane that names
        // none has no content to read.
        if (lane_kind == .curve and curve == null) {
            try self.emit(
                .address_invalid,
                span,
                "a curve lane bound to the SMF anchor \"{s}\" reads one of " ++
                    ":cc, :bend, :pressure or :velocity",
                .{id},
            );
            return null;
        }
        const chs = (try self.channelSet(ch_node.?, span, id)) orelse return null;
        return .{
            .anchor = anchor.id,
            .address = .{
                .smf = .{
                    // 0, not 1, for a `:track` that will not read: the manifest
                    // bounds it to 1 and up, so 0 cannot be mistaken for the
                    // file's first track (`narrow`'s header).
                    .track = narrow.orZero(u16, readNumber(tree, track_node.?)),
                    .ch = chs,
                    .key = if (kvNode(tree, children, "key")) |n| try self.noteKey(n) else null,
                    .curve = curve,
                },
            },
        };
    }

    /// A binding to an Impulse Tracker module: `:channel`, and for a
    /// curve lane one `:column`, with its `:fx` letter when the column
    /// is `fx`.
    fn itBinding(
        self: *Ctx,
        form: NodeIndex,
        anchor: *const Doc.Anchor,
        lane_kind: Doc.LaneKind,
    ) Error!?Doc.Binding {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const id = anchor.id;
        if (try self.foreignKeys(
            children,
            span,
            id,
            &.{ "track", "ch", "cc", "bend", "pressure", "velocity", "key" },
            ":{s} addresses a Standard MIDI File, and \"{s}\" is an Impulse Tracker module",
        )) return null;
        const channel_node = kvNode(tree, children, "channel") orelse {
            try self.emit(
                .address_invalid,
                span,
                "a lane bound to the IT anchor \"{s}\" names :channel",
                .{id},
            );
            return null;
        };
        const column = itColumn(tree, children);
        // The mirror of the SMF surface check: a bound IT curve lane
        // "reads one column" (plan 02, "(lane …)"), and the manifest
        // cannot say so because `:column` is legal on a NATIVE curve
        // lane's sibling keys and the anchor's kind is a second form
        // away.
        if (lane_kind == .curve and column == null) {
            try self.emit(
                .address_invalid,
                span,
                "a curve lane bound to the IT anchor \"{s}\" reads one :column — vol, pan or fx",
                .{id},
            );
            return null;
        }
        return .{ .anchor = anchor.id, .address = .{ .it = .{
            .channel = narrow.wireChannel(u6, readNumber(tree, channel_node)),
            .column = column,
            .fx = itFx(tree, children),
        } } };
    }

    /// The first of `keys` present on the lane, said as `address_invalid`
    /// with `fmt` over the key and the anchor's id. These are the OTHER
    /// format's keys, which the schema cannot refuse because it sees the
    /// lane and the anchor one at a time. True when one was found.
    fn foreignKeys(
        self: *Ctx,
        children: []const NodeIndex,
        span: Ast.Span,
        id: []const u8,
        keys: []const []const u8,
        comptime fmt: []const u8,
    ) Error!bool {
        for (keys) |wrong| {
            if (kvNode(self.tree, children, wrong) == null) continue;
            try self.emit(.address_invalid, span, fmt, .{ wrong, id });
            return true;
        }
        return false;
    }

    /// A bound SMF lane's `:ch`: one channel (`:ch 2`) or a vector of
    /// several (`:ch [1 2]`), each through `wireChannel` exactly as the
    /// single always was, so `:ch [3]` and `:ch 3` are one address.
    ///
    /// The manifest already bounds each element to 1..16 and the vector
    /// to 1..16 elements; what it cannot see is that a set is a SET —
    /// an empty vector names no channel at all and a repeated one names
    /// a channel twice, and both are `address_invalid` here, with the
    /// lane's own span.
    fn channelSet(self: *Ctx, node: NodeIndex, span: Ast.Span, id: []const u8) Error!?Doc.Channels {
        const tree = self.tree;
        if (tree.tagOf(node) != .vector) {
            return Doc.Channels.single(narrow.wireChannel(u4, readNumber(tree, node)));
        }
        const elems = tree.vectorElements(node);
        if (elems.len == 0) {
            try self.emit(
                .address_invalid,
                span,
                "a lane bound to the SMF anchor \"{s}\" reads at least one channel, and :ch [] " ++
                    "names none",
                .{id},
            );
            return null;
        }
        var set: Doc.Channels = .none;
        for (elems) |e| {
            const c = narrow.wireChannel(u4, readNumber(tree, e));
            if (set.has(c)) {
                try self.emit(
                    .address_invalid,
                    span,
                    "a lane bound to the SMF anchor \"{s}\" names channel {d} twice in its :ch set",
                    .{ id, @as(u8, c) + 1 },
                );
                return null;
            }
            set = set.with(c);
        }
        return set;
    }

    /// `in_phrase` is `readLane`'s: inside a phrase a `:at` may not be a
    /// relation, and `readPosition` says so.
    fn readNote(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Note {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);

        const at_node = kvNode(tree, children, "at") orelse return null;
        const dur_node = kvNode(tree, children, "dur") orelse return null;
        const key_node = kvNode(tree, children, "key") orelse return null;
        const placed = (try self.readPosition(at_node, in_phrase)) orelse return null;
        const at = placed.at;
        const dur = (try self.duration(dur_node, at)) orelse return null;
        const key = (try self.noteKey(key_node)) orelse return null;

        return .{
            .at = at,
            .at_rel = placed.rel,
            .dur = dur,
            .key = key,
            .vel = if (kvNode(
                tree,
                children,
                "vel",
            )) |n| narrow.orZero(u7, readNumber(tree, n)) else default_vel,
            .ch = if (kvNode(
                tree,
                children,
                "ch",
            )) |n| narrow.wireChannel(u4, readNumber(tree, n)) else default_note_ch,
            .off_vel = if (kvNode(
                tree,
                children,
                "off-vel",
            )) |n| narrow.orZero(u7, readNumber(tree, n)) else null,
            .span = .{ .start = span.start, .end = span.end },
        };
    }

    fn readKeyframe(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Keyframe {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);

        const at_node = kvNode(tree, children, "at") orelse return null;
        const placed = (try self.readPosition(at_node, in_phrase)) orelse return null;

        // Each component through `narrow.f32OrZero`: the manifest's
        // `:repr f32` refuses a value f32 cannot hold (`1e39`, or `1e999`,
        // which SJON reads as an infinity) as `sjon_diagnostic`, and the
        // reader keeps a 0 in its place rather than the infinity
        // `@floatCast` would answer — which reached every exporter and the
        // score of a host that builds a document that loaded with errors.
        var value: [4]f32 = .{ 0, 0, 0, 0 };
        var ncomp: u3 = 1;
        if (kvNode(tree, children, "value")) |node| {
            if (tree.tagOf(node) == .vector) {
                const elems = tree.vectorElements(node);
                const n = @min(elems.len, 4);
                ncomp = @intCast(@max(n, 1));
                for (elems[0..n], 0..) |e, i| value[i] = narrow.f32OrZero(readNumber(tree, e));
            } else {
                value[0] = narrow.f32OrZero(readNumber(tree, node));
            }
        }
        return .{
            .at = placed.at,
            .at_rel = placed.rel,
            .value = value,
            .ncomp = ncomp,
            .ease_src = if (kvNode(tree, children, "ease")) |n| try self.slice(n) else default_ease,
            .span = .{ .start = span.start, .end = span.end },
        };
    }

    /// A clip on the timeline. Inside a phrase there are none to read —
    /// `laneContent` says `clip_nested` instead — so `in_phrase` is false
    /// by construction and the `:at` may be a relation.
    fn readClip(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Clip {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);

        const at_node = kvNode(tree, children, "at") orelse return null;
        const phrase_node = kvNode(tree, children, "phrase") orelse return null;
        const placed = (try self.readPosition(at_node, in_phrase)) orelse return null;
        const at = placed.at;

        // `:offset` is a position INTO the phrase and `:length` the
        // window measured from it, so both are durations and both are
        // anchored at this clip's own `:at` — the tick the phrase-local
        // time starts at on this timeline. The printer spells them with
        // the same anchor, which is what makes them read back exactly.
        const offset: i64 = if (kvNode(tree, children, "offset")) |n|
            (try self.duration(n, at)) orelse 0
        else
            0;
        const length: ?i64 = if (kvNode(tree, children, "length")) |n|
            try self.duration(n, at)
        else
            null;

        return .{
            .at = at,
            .at_rel = placed.rel,
            .phrase = try self.symbol(phrase_node),
            .repeat = if (kvNode(
                tree,
                children,
                "repeat",
            )) |n| narrow.orZero(u32, readNumber(tree, n)) else default_repeat,
            .offset = offset,
            .length = length,
            .transpose = if (kvNode(
                tree,
                children,
                "transpose",
            )) |n| narrow.orZero(i8, readNumber(tree, n)) else default_transpose,
            .span = .{ .start = span.start, .end = span.end },
        };
    }

    /// A point event. `in_phrase` is `readLane`'s: inside a phrase a
    /// `:at` may not be a relation (`relation_invalid`).
    fn readEvent(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Event {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const at_node = kvNode(tree, children, "at") orelse return null;
        const placed = (try self.readPosition(at_node, in_phrase)) orelse return null;
        return .{
            .at = placed.at,
            .at_rel = placed.rel,
            .span = .{ .start = span.start, .end = span.end },
        };
    }

    // ---- placements ---------------------------------------------------

    /// One `(place …)` per root, in document order, each with the number of
    /// `(lane …)` roots the forest put before it — how the exporter
    /// interleaves writers. The forest is walked rather than the forms
    /// list alone because `lane_offset` is a fact about the roots between
    /// them.
    fn readPlaces(
        self: *Ctx,
        forest: []const NodeIndex,
        forms: []const NodeIndex,
    ) Error![]Doc.Place {
        var out: std.ArrayList(Doc.Place) = .empty;
        var lanes_before: u32 = 0;
        var next: usize = 0;
        for (forest) |idx| {
            const what = self.classify(idx) orelse continue;
            switch (what) {
                .lane => lanes_before += 1,
                .place => {
                    if (next >= forms.len) continue;
                    if (try self.readPlace(forms[next], lanes_before)) |p| {
                        try out.append(self.arena, p);
                    }
                    next += 1;
                },
                else => {},
            }
        }
        // Total: a form the partition saw and the walk did not (it cannot
        // happen) is still read, at the lane count the forest ended with.
        while (next < forms.len) : (next += 1) {
            if (try self.readPlace(forms[next], lanes_before)) |p| {
                try out.append(self.arena, p);
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    /// One `(place …)`: the phrase, its landing, the repeat and its binds,
    /// in document order. A form missing `:phrase` or a readable `:at`
    /// places nothing and is dropped, as a clip is.
    fn readPlace(self: *Ctx, form: NodeIndex, lane_offset: u32) Error!?Doc.Place {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const phrase_node = kvNode(tree, children, "phrase") orelse return null;
        const at_node = kvNode(tree, children, "at") orelse return null;
        const placed = (try self.readPosition(at_node, false)) orelse return null;

        var binds: std.ArrayList(Doc.Bind) = .empty;
        for (children) |child| {
            if (tree.tagOf(child) != .form) continue;
            if (!std.mem.eql(u8, tree.formHeader(child).head, "bind")) continue;
            if (try self.readBind(child)) |b| try binds.append(self.arena, b);
        }
        return .{
            .phrase = try self.symbol(phrase_node),
            .at = placed.at,
            .at_rel = placed.rel,
            .repeat = if (kvNode(
                tree,
                children,
                "repeat",
            )) |n| narrow.orZero(u32, readNumber(tree, n)) else default_repeat,
            .binds = try binds.toOwnedSlice(self.arena),
            .lane_offset = lane_offset,
            .span = .{ .start = span.start, .end = span.end },
        };
    }

    /// One `(bind …)`. The two value spans are kept beside the form's, so
    /// a check about an output or an idle points at the value rather than
    /// at the whole bind.
    fn readBind(self: *Ctx, form: NodeIndex) Error!?Doc.Bind {
        const tree = self.tree;
        const children = tree.formHeader(form).children;
        const span = tree.spanOf(form);
        const lane_node = kvNode(tree, children, "lane") orelse return null;
        const target_node = kvNode(tree, children, "target") orelse return null;

        var output: ?Doc.EventOutput = null;
        var output_span: Diag.Span = .{ .start = 0, .end = 0 };
        if (kvNode(tree, children, "output")) |n| {
            output_span = diagSpan(tree, n);
            if (tree.tagOf(n) == .symbol) {
                output = std.meta.stringToEnum(Doc.EventOutput, tree.symbolText(n));
            }
        }

        var idle: ?Doc.Idle = null;
        var idle_span: Diag.Span = .{ .start = 0, .end = 0 };
        if (kvNode(tree, children, "idle")) |n| {
            idle_span = diagSpan(tree, n);
            // A scalar or a 1-4 component vector, read exactly as a
            // keyframe's value is: each component narrowed to f32, and a
            // width past four cut (the manifest already refused it).
            var value: [4]f32 = .{ 0, 0, 0, 0 };
            var ncomp: u3 = 1;
            if (tree.tagOf(n) == .vector) {
                const elems = tree.vectorElements(n);
                const count = @min(elems.len, 4);
                ncomp = @intCast(@max(count, 1));
                for (elems[0..count], 0..) |e, i| value[i] = narrow.f32OrZero(readNumber(tree, e));
            } else {
                value[0] = narrow.f32OrZero(readNumber(tree, n));
            }
            idle = .{ .value = value, .ncomp = ncomp };
        }

        return .{
            .lane = try self.symbol(lane_node),
            .target = try self.symbol(target_node),
            .output = output,
            .idle = idle,
            .span = .{ .start = span.start, .end = span.end },
            .output_span = output_span,
            .idle_span = idle_span,
        };
    }

    // ---- phrases ------------------------------------------------------

    fn readPhrases(self: *Ctx, forms: []const NodeIndex) Error![]Doc.Phrase {
        const tree = self.tree;
        var out: std.ArrayList(Doc.Phrase) = .empty;
        for (forms) |form| {
            const children = tree.formHeader(form).children;
            const span = tree.spanOf(form);
            const name_node = kvNode(tree, children, "name") orelse continue;
            // A phrase's `:length` is the one duration with no `:at` to
            // be measured from — the fragment starts where it starts, at
            // phrase-local tick 0 — so it resolves from the origin, which
            // is what anchoring it at 0 would give anyway.
            const length: i64 = if (kvNode(tree, children, "length")) |n|
                (try self.resolve(n)) orelse 0
            else
                0;

            var lanes: std.ArrayList(Doc.Lane) = .empty;
            for (children) |child| {
                if (tree.tagOf(child) != .form) continue;
                if (!std.mem.eql(u8, tree.formHeader(child).head, "lane")) continue;
                try lanes.append(self.arena, try self.readLane(child, null));
            }
            try out.append(self.arena, .{
                .name = try self.symbol(name_node),
                .length = length,
                .lanes = try lanes.toOwnedSlice(self.arena),
                .span = .{ .start = span.start, .end = span.end },
            });
        }
        return out.toOwnedSlice(self.arena);
    }

    // ---- pass-through -------------------------------------------------

    fn readPassthrough(self: *Ctx, forms: []const NodeIndex) Error![]Doc.Passthrough {
        const tree = self.tree;
        var out: std.ArrayList(Doc.Passthrough) = .empty;
        for (forms) |form| {
            const hdr = tree.formHeader(form);
            const span = tree.spanOf(form);

            // tempura emits the transport and the tempo map itself
            // (plan 08, "Pass-through"), so a document that also says
            // them has two owners of one thing.
            if (std.mem.eql(u8, hdr.head, "transport") or std.mem.eql(u8, hdr.head, "tempo")) {
                try self.emit(
                    .passthrough_conducts,
                    span,
                    "tempura emits ({s} …) itself at export; a timeline document says tempo " ++
                        "with (tempo-point …)",
                    .{hdr.head},
                );
            }

            var comments: std.ArrayList([]const u8) = .empty;
            for (tree.commentSpans(tree.leading_comments_index[form.raw()])) |c| {
                try comments.append(
                    self.arena,
                    try self.arena.dupe(u8, self.source[c.start..c.end]),
                );
            }

            try out.append(self.arena, .{
                .head = try self.arena.dupe(u8, hdr.head),
                .text = try self.arena.dupe(u8, self.source[span.start..span.end]),
                .comments = try comments.toOwnedSlice(self.arena),
                .span = .{ .start = span.start, .end = span.end },
            });
        }
        return out.toOwnedSlice(self.arena);
    }

    // ---- readers ------------------------------------------------------

    /// A position SLOT as read: the tick, and the relation that placed it
    /// when one did.
    const Placed = struct { at: i64, rel: ?Doc.Relation = null };

    /// A position slot — a literal through the working map, or a relation
    /// landed on the settled landmarks. Null, the complaint made, when
    /// either fails: a slot is dropped the same way whatever it was
    /// written as.
    fn readPosition(self: *Ctx, node: NodeIndex, in_phrase: bool) Error!?Placed {
        if (self.tree.tagOf(node) != .form) {
            const at = (try self.resolve(node)) orelse return null;
            return .{ .at = at };
        }
        const rel = (try self.readRelation(node, in_phrase)) orelse return null;
        // Every landmark has settled before the first lane is read.
        const landed = try Relations.land(self.gpa, self.tables.?, &self.map, rel, self.diags);
        const landing = landed orelse return null;
        return .{ .at = landing.tick, .rel = rel };
    }

    /// One relation form — `(start close)`, `(end close -1b)`, `(at-cue
    /// accent 0.25b)` — as a value; null with `relation_invalid` said.
    ///
    /// The manifest types each argument on its own and lets any NUMBER of
    /// them through (`:positional` is one policy for every child of a
    /// form), so the ARITY is asked here: a landmark's name, then at most
    /// one offset, and no keyword. `in_phrase` marks a relation inside a
    /// phrase's lane, where none may be written at all.
    fn readRelation(self: *Ctx, form: NodeIndex, in_phrase: bool) Error!?Doc.Relation {
        const tree = self.tree;
        const hdr = tree.formHeader(form);
        const span = tree.spanOf(form);
        if (in_phrase) {
            try self.emit(
                .relation_invalid,
                span,
                "a phrase starts at its own tick 0 and is placed by a clip, so a relation has " ++
                    "nothing to land on inside one; write it on the lane that places the phrase",
                .{},
            );
            return null;
        }
        if (!nsIs(hdr.namespace, "tempura")) return self.refuseRelation(span);
        const edge = Doc.Edge.ofHead(hdr.head) orelse return self.refuseRelation(span);

        var args: [2]NodeIndex = undefined;
        var nargs: usize = 0;
        for (hdr.children) |child| {
            if (nargs == args.len or tree.tagOf(child) == .kvpair) return self.refuseRelation(span);
            args[nargs] = child;
            nargs += 1;
        }
        if (nargs == 0 or tree.tagOf(args[0]) != .symbol) return self.refuseRelation(span);
        const offset = if (nargs == 2) literalOf(tree, args[1]) orelse
            return self.refuseRelation(span)
        else
            null;
        const target = try self.symbol(args[0]);
        if (target.len == 0) return self.refuseRelation(span);
        if (offset) |off| {
            if (off.unit == .f) self.wrote_frames = true;
        }
        return .{
            .edge = edge,
            .target = target,
            .offset = offset,
            .span = diagSpan(tree, form),
            .target_span = diagSpan(tree, args[0]),
            .offset_span = if (nargs == 2) diagSpan(tree, args[1]) else .{ .start = 0, .end = 0 },
        };
    }

    /// `relation_invalid` at a form that is not a well-formed relation.
    fn refuseRelation(self: *Ctx, span: Ast.Span) Error!?Doc.Relation {
        try self.emit(
            .relation_invalid,
            span,
            "a relation is one landmark and at most one offset, written (start close), " ++
                "(end close -1b) or (at-cue accent 0.25b)",
            .{},
        );
        return null;
    }

    /// One position edge of a landmark — a section's `:at`, its `:until`,
    /// a cue's `:at` — as read: a literal resolved to its tick, or a
    /// relation. Null, the complaint made, when neither reads.
    fn readEdge(self: *Ctx, node: NodeIndex) Error!?EdgeRead {
        if (self.tree.tagOf(node) == .form) {
            const rel = (try self.readRelation(node, false)) orelse return null;
            return .{ .def = .{ .rel = rel } };
        }
        const lit = literalOf(self.tree, node);
        const at = (try self.resolve(node)) orelse return null;
        const span = diagSpan(self.tree, node);
        return .{ .def = .{ .tick = .{ .at = at, .span = span } }, .lit = lit };
    }

    /// A position literal, resolved through the working map.
    fn resolve(self: *Ctx, node: NodeIndex) Error!?i64 {
        const lit = literalOf(self.tree, node) orelse {
            try self.emit(
                .unit_required,
                self.tree.spanOf(node),
                "a position needs a unit: q, t, bar, b, s or f",
                .{},
            );
            return null;
        };
        if (lit.unit == .f) self.wrote_frames = true;
        const answer = self.map.tickFromLiteral(lit) catch {
            try self.emit(
                .tick_overflow,
                self.tree.spanOf(node),
                "this position is not a point on the grid",
                .{},
            );
            return null;
        };
        switch (answer) {
            .tick => |t| return t,
            // A frame that landed between ticks: the floored tick stands,
            // never a wrap — the warning says what the document's own
            // rate could not place exactly.
            .inexact => |t| {
                try self.warn(
                    .frame_inexact,
                    self.tree.spanOf(node),
                    "this frame position lands between ticks at this document's rate; it names " ++
                        "the tick beneath it, never a wrapped one",
                    .{},
                );
                return t;
            },
            .err => |code| {
                if (code == .frame_rate_missing) {
                    try self.emit(
                        code,
                        self.tree.spanOf(node),
                        "this document declares no :fps, so a frame position cannot resolve",
                        .{},
                    );
                } else {
                    try self.emit(
                        code,
                        self.tree.spanOf(node),
                        "this position is not a point on the grid",
                        .{},
                    );
                }
                return null;
            },
        }
    }

    /// A DURATION — `:dur`, `:offset`, a clip's `:length` — measured
    /// from the form's own `:at` (plan 03, "Positions").
    ///
    /// All six units go through `TimeMap.durationTicks`, which owns the
    /// anchoring: a `bar` lands in the bar it reaches rather than in the
    /// bar the origin's meter would have made it, a `b` is its beat
    /// twin, an `s` and an `f` are wall-clock from `at` — the frame at
    /// the document's declared rate — and `q` / `t` are grid units that
    /// no anchor can change. Under one meter every answer is bit for bit
    /// the one the unanchored reader gives.
    ///
    /// The printer inverts exactly this, through
    /// `TimeMap.spellDuration` with the same `at`, which is what keeps
    /// the round trip an identity across a meter change.
    fn duration(self: *Ctx, node: NodeIndex, at: i64) Error!?i64 {
        const lit = literalOf(self.tree, node) orelse {
            try self.emit(
                .unit_required,
                self.tree.spanOf(node),
                "a duration needs a unit: q, t, bar, b, s or f",
                .{},
            );
            return null;
        };
        if (lit.unit == .f) self.wrote_frames = true;
        const answer = self.map.durationTicks(lit, at) catch {
            try self.emit(
                .tick_overflow,
                self.tree.spanOf(node),
                "this duration is not a span of the grid",
                .{},
            );
            return null;
        };
        switch (answer) {
            .tick => |t| return t,
            // The frame twin of `resolve`'s arm: the floored landing
            // stands, and the warning says the duration's end is not a
            // tick start of this document's rate.
            .inexact => |t| {
                try self.warn(
                    .frame_inexact,
                    self.tree.spanOf(node),
                    "this frame duration's end lands between ticks at this document's rate; it " ++
                        "spans to the tick beneath it, never a wrapped one",
                    .{},
                );
                return t;
            },
            .err => |code| {
                if (code == .frame_rate_missing) {
                    try self.emit(
                        code,
                        self.tree.spanOf(node),
                        "this document declares no :fps, so a frame duration cannot resolve",
                        .{},
                    );
                } else {
                    try self.emit(
                        code,
                        self.tree.spanOf(node),
                        "this duration is not a span of the grid",
                        .{},
                    );
                }
                return null;
            },
        }
    }

    /// `:key`: the MIDI number, or the note name that reads better
    /// (`"C4"` is 60, sharps `#`, flats `b` — the midi set's convention,
    /// midi 02).
    fn noteKey(self: *Ctx, node: NodeIndex) Error!?u7 {
        if (self.tree.tagOf(node) != .string) return narrow.orZero(u7, readNumber(self.tree, node));
        const spelling = self.tree.stringText(node);
        return parseNoteName(spelling) orelse {
            // The manifest types the slot as a string and says the
            // spelling is checked host-side, so this is the rule's home
            // and the message names the spelling it could not read.
            try self.emit(
                .note_key_invalid,
                self.tree.spanOf(node),
                "\"{s}\" is not a note name: a letter A-G, any number of # or b, then the octave",
                .{spelling},
            );
            return null;
        };
    }

    /// The effective `:key` on `form` as a symbol name — the author's,
    /// else the manifest's `:default`. GLOBAL forms only; see
    /// `default_vel`'s note for why the slot-locals cannot use this.
    fn effSymbol(self: *const Ctx, form: NodeIndex, key: []const u8) ?[]const u8 {
        const ev = self.view.getEffectiveValue(form, key) orelse return null;
        return switch (ev) {
            .author => |node| if (self.tree.tagOf(
                node,
            ) == .symbol) self.tree.symbolText(node) else null,
            .default => |entry| switch (entry.value) {
                .keyword => |k| k,
                .string => |s| s,
                else => null,
            },
        };
    }

    /// A string value, copied into the document's arena.
    fn text(self: *Ctx, node: NodeIndex) Error![]const u8 {
        if (self.tree.tagOf(node) != .string) return "";
        return self.arena.dupe(u8, self.tree.stringText(node));
    }

    /// A symbol value, copied into the document's arena.
    fn symbol(self: *Ctx, node: NodeIndex) Error![]const u8 {
        if (self.tree.tagOf(node) != .symbol) return "";
        return self.arena.dupe(u8, self.tree.symbolText(node));
    }

    /// A node's own SOURCE TEXT, copied — what `:ease`, `:query` and
    /// `:expr` keep, because those vocabularies are pacer's and SJON's
    /// and tempura carries them rather than re-spelling them.
    fn slice(self: *Ctx, node: NodeIndex) Error![]const u8 {
        const span = self.tree.spanOf(node);
        return self.arena.dupe(u8, self.source[span.start..span.end]);
    }
};

// ---------------------------------------------------------------------
// Free helpers
// ---------------------------------------------------------------------

// ---------------------------------------------------------------------
// The two file conductors (plan 03, "Three conductors", rules 2 and 3)
// ---------------------------------------------------------------------

/// A conductor's tables as a file states them, and what was odd about
/// the file. Arena-backed: `deinit` frees both tables and the report.
///
/// Public because a conductor is not only a document's: `tempura dump`
/// reads bytes into a `Sequence` or a `Module` and needs the same tables
/// with no `(timeline …)` anywhere in sight — which is also the only way
/// a SMPTE division ever reaches rule 2, since a dump carries the
/// CONVERTED PPQ and never the SMPTE word (plan 05, "Chunks").
pub const Conductor = struct {
    tempo: []Doc.TempoPoint,
    meter: []Doc.MeterPoint,
    diags: Diag.List,
    arena: std.heap.ArenaAllocator,
    /// Where the anchored material ENDS, in ticks: the last event of
    /// the file for rule 2, the walk's total for rule 3. A conducted
    /// document's events are the anchor's, so this is the other half of
    /// plan 02's `:length` default for one — without it a document whose
    /// content is all in its file has a length of zero and a playhead
    /// that cannot leave tick 0.
    end: i64 = 0,
    /// The timing walk rule 3 built these tables from, for the caller
    /// that needs more of it than the tempo: the tracker position at a
    /// tick (`time/Playhead.orderRowAt`) and a bound lane's content both
    /// read it, and walking the module a second time to get it would be
    /// a second answer to a question with one. Null for an SMF
    /// conductor. `deinit` frees it; a caller that wants to keep it
    /// takes it out and leaves null behind.
    rowmap: ?itf.walk.RowMap = null,

    /// Frees both tables, the report and the walk (when it is still
    /// here); every slice read out of this conductor dies with it.
    pub fn deinit(self: *Conductor) void {
        if (self.rowmap) |*r| r.deinit();
        self.diags.deinit();
        self.arena.deinit();
    }

    /// The tables `timeTables` takes, borrowed from this conductor's
    /// arena: valid until `deinit`.
    pub fn tables(self: *const Conductor) TimeTables {
        return .{ .tempo = self.tempo, .meter = self.meter, .end = self.end };
    }
};

/// The conductor's tables for the anchor named `id` — the ONE owner of
/// plan 03's rules 2 and 3 over a finished `Doc`.
///
/// Three layers ask this question: the load, while it is lowering the
/// source (`Ctx.conductorTables`); `mapOf`, for a consumer that holds a
/// document; and `time/derive.conduct`, for the derivation. Each used to
/// choose an arm for itself, and the by-reference arm was missing from
/// all three — a conducted anchor whose file the resolver had ALREADY
/// read and verified was timed by the placeholder, with no diagnostic
/// anywhere (the final review's C1). There is one arm-chooser now:
///
///   * the anchor's INLINE tier when the document carries one — the
///     `Sequence` / `Module` is right there;
///   * otherwise the anchor's own bytes, read into a transient
///     `Sequence` / `Module` and handed to the same two functions. Plan
///     02 makes a by-reference anchor first class and plan 03 draws no
///     line at all, so neither does this;
///   * `null` when neither is in hand, which is the only case that keeps
///     the placeholder (`conductedPlaceholder`).
///
/// `bytes` is `Doc.conductor_bytes`: verified against `:size` and
/// `:sha256` and copied into the document's arena while it was read, so
/// no caller here needs a resolver and no two callers can disagree.
///
/// The transient read is released before returning, which is sound
/// because `Conductor` copies both tables into an arena of its own and
/// an IT `RowMap` is arena-backed with nothing borrowed from the module
/// it walked.
///
/// A read that came back with an ERROR is `null` — those bytes are not a
/// readable file of the anchor's kind, whatever their `:size` and
/// `:sha256` say, and timing a document off the empty value a total
/// reader hands back would be worse than the placeholder. `:sha256`
/// answers "is this the file the document was written against"; it
/// cannot answer "is this a `.mid`". The reader's individual complaints
/// are NOT forwarded (they index the anchor's bytes, and a map is not
/// where a file is diagnosed — `tempura dump` and `tempura inspect`
/// are); the caller says `anchor_unavailable` naming the kind instead.
/// What matters for TIME on a file that DID read — format 2, an inexact
/// division, a walk past the ceiling — is said by `smfConductor` /
/// `itConductor` themselves.
///
/// Caller releases with `deinit()`.
pub fn conductorOf(
    gpa: Allocator,
    doc: *const Doc.Doc,
    id: Doc.AnchorId,
    bytes: ?[]const u8,
) Error!?Conductor {
    const anchor = doc.anchorById(id) orelse return null;
    for (doc.midi) |*tier| {
        if (std.mem.eql(u8, tier.anchor, id)) {
            return try smfConductor(gpa, &tier.sequence, anchor.span);
        }
    }
    for (doc.it) |*tier| {
        if (std.mem.eql(u8, tier.anchor, id)) {
            return try itConductor(gpa, &tier.module, anchor.span);
        }
    }
    const raw = bytes orelse return null;
    switch (anchor.kind) {
        .smf => {
            var read = try smf.read(gpa, raw);
            defer read.deinit();
            if (read.diags.hasErrors()) return null;
            return try smfConductor(gpa, &read.sequence, anchor.span);
        },
        .it => {
            var read = try itf.read.read(gpa, raw);
            defer read.deinit();
            if (read.diags.hasErrors()) return null;
            return try itConductor(gpa, &read.module, anchor.span);
        },
    }
}

/// Whether `doc` is conducted by an anchor whose time nobody could
/// produce: it names a `:conductor`, the anchor exists, and neither an
/// inline tier nor the anchor's verified bytes are here — so every
/// position the document answers is plan 03's placeholder (500 000
/// microseconds per quarter note in `[4 4]`) and not the file's.
///
/// One predicate, three readings of it: the load and `time/derive` raise
/// `anchor_unavailable` as an ERROR on it, and `tempura export-score`
/// refuses — a transport of `:bpm 120` under a header that names a
/// conductor is a wrong score, not a score with a warning. The states it
/// is FALSE for are the honest ones: an inline tier, a file that was read
/// and verified, and a document that conducts itself.
pub fn conductedPlaceholder(doc: *const Doc.Doc) bool {
    const id = doc.conductor orelse return false;
    if (doc.anchorById(id) == null) return false;
    if (doc.conductor_bytes != null) return false;
    for (doc.midi) |*tier| {
        if (std.mem.eql(u8, tier.anchor, id)) return false;
    }
    for (doc.it) |*tier| {
        if (std.mem.eql(u8, tier.anchor, id)) return false;
    }
    return true;
}

/// Rule 2: every `set-tempo` in EVERY track merged by tick, each `us` as
/// written, and `time-signature` likewise with `nn` and `2^dd` as
/// `[n d]`. Equal ticks keep file order and the last wins. SMF tick `k`
/// becomes `k · TPQ / PPQ`, exact or nearest with `division_inexact`
/// counted once for the whole dump.
///
/// A SMPTE file is ONE segment at 120 quarter notes per minute over the
/// converted PPQ — its ticks are wall-clock by definition and that
/// segment reproduces every one of them exactly — and its own tempo
/// events are kept in the dump and ignored for timing.
///
/// `span` is what every diagnostic carries: the anchor's, for a
/// document, and the caller's choice otherwise.
pub fn smfConductor(gpa: Allocator, seq: *const smf.Sequence, span: Diag.Span) Error!Conductor {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    const arena = arena_state.allocator();

    if (seq.format == 2) try diags.add(
        .smf_format2,
        .err,
        span,
        "a format 2 file's tracks are independent sequences, not simultaneous ones, " ++
            "so it conducts nothing",
        .{},
    );

    const ppq = seq.division.pulsesPerQuarter();
    const smpte = seq.division == .smpte;
    if (Grid.ticksPerSmfTick(ppq) == null) try diags.add(
        .division_inexact,
        .warning,
        span,
        "division {d} does not divide the grid, " ++
            "so every tick of this file lands on its nearest one",
        .{ppq},
    );

    var points = try smfPoints(arena, seq, span);
    try sayPoints(&diags, &points, span);
    // The tempo the converted grid was derived for — 120 quarter notes
    // per minute, an integer, so the one SMPTE segment keeps plan 03's
    // integer path — and the number the writer and the bridge put on
    // every `set-tempo` of that grid (`Division.tempoOnGrid`): one owner.
    if (smpte) try points.tempo.append(arena, .{
        .tick = 0,
        .tempo = .{ .us = smf.Division.smpte_tempo_us },
        .span = span,
    });

    const tempo = try mergeByTick(arena, Doc.TempoPoint, points.tempo.items);
    const meter = try mergeByTick(arena, Doc.MeterPoint, points.meter.items);
    return .{
        .tempo = try seedTempo(arena, tempo, span),
        .meter = try seedMeter(arena, meter, span),
        .diags = diags,
        .arena = arena_state,
        .end = points.end,
    };
}

/// What `smfPoints` found that the conductor has to say, with `span`:
/// a SMPTE file's tempo events, kept and not believed; and the events
/// past the grid's ceiling, which `Grid.smfToTicks` saturates AT it —
/// plan 03's rule that the ceiling is a diagnostic and never a wrap, and
/// the SMF half of `itConductor`'s `tick_overflow`. Said once for the
/// file, because every event of every track is counted: a bound lane
/// that reads one of them says so again for itself (`time/derive`).
fn sayPoints(diags: *Diag.List, points: *const SmfPoints, span: Diag.Span) Error!void {
    if (points.ignored > 0) try diags.add(
        .smpte_tempo_ignored,
        .warning,
        span,
        "{d} set-tempo event(s) of a SMPTE file are kept in the dump and not believed: " ++
            "SMPTE ticks are wall-clock",
        .{points.ignored},
    );
    if (points.past_ceiling > 0) try diags.add(
        .tick_overflow,
        .err,
        span,
        "{d} event(s) of this file sit past the grid ceiling {d}; each is read at the " ++
            "ceiling, not where the file puts it",
        .{ points.past_ceiling, Grid.MAX_TICK },
    );
}

/// What rule 2 reads out of a sequence's tracks: every tempo and meter
/// event as a point on the converted grid, in file order; how many tempo
/// events a SMPTE file had (kept in the dump, not believed); how many
/// events of any kind sit past the grid's ceiling; and the tick its last
/// event lands on.
const SmfPoints = struct {
    tempo: std.ArrayList(Doc.TempoPoint) = .empty,
    meter: std.ArrayList(Doc.MeterPoint) = .empty,
    ignored: usize = 0,
    past_ceiling: usize = 0,
    end: i64 = 0,
};

fn smfPoints(arena: Allocator, seq: *const smf.Sequence, span: Diag.Span) Error!SmfPoints {
    const ppq = seq.division.pulsesPerQuarter();
    const smpte = seq.division == .smpte;
    var out: SmfPoints = .{};
    for (seq.tracks) |track| {
        for (track.events) |e| {
            const at = Grid.smfToTicks(e.at, ppq);
            if (at.overflow) out.past_ceiling += 1;
            out.end = @max(out.end, at.tick);
        }
        for (track.events) |e| switch (e.kind) {
            .set_tempo => {
                if (smpte) {
                    out.ignored += 1;
                    continue;
                }
                // Zero microseconds a quarter has no meaning and the
                // reader already said so with its own span.
                if (e.payload.tempo == 0) continue;
                try out.tempo.append(arena, .{
                    .tick = Grid.smfToTicks(e.at, ppq).tick,
                    .tempo = .{ .us = e.payload.tempo },
                    .span = span,
                });
            },
            .time_signature => {
                const t = e.payload.time_sig;
                try out.meter.append(arena, .{
                    .tick = Grid.smfToTicks(e.at, ppq).tick,
                    .n = t.nn,
                    // RP-001 writes the denominator as its power of two.
                    // Past `2^7` there is no byte to hold it, and past
                    // `32` no meter tempura admits — which `TimeMap`
                    // says with `meter_map_invalid` rather than this
                    // clamping the file into a lie.
                    .d = if (t.dd < 8) @as(u8, 1) << @intCast(t.dd) else 0,
                    .span = span,
                });
            },
            else => {},
        };
    }
    return out;
}

/// Rule 3: the timing walk. One segment per tempo change, in IT ticks
/// scaled by `Grid.IT_TICK`, and `qpm` IS the IT tempo (the
/// 24-ticks-per-quarter convention, plan 06). Bars come from the
/// module's highlight `[minor major]` as one `[major / minor, 4]` meter
/// point at tick 0, and `[4 4]` when the module states none.
pub fn itConductor(gpa: Allocator, module: *const itf.Module, span: Diag.Span) Error!Conductor {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    const arena = arena_state.allocator();

    var rowmap = try itf.walk.derive(gpa, module, .{});
    errdefer rowmap.deinit();
    try diags.extend(rowmap.diags.items());

    var tempo: std.ArrayList(Doc.TempoPoint) = .empty;
    var over = false;
    for (rowmap.segments) |seg| {
        // IT ticks times 1 921 920 in `i128`, so the grid's ceiling is a
        // CHECK and never a wrap: a module whose walk runs past it is
        // `tick_overflow` and the segments past it are dropped.
        const tick = @as(i128, seg.start_tick) * Grid.IT_TICK;
        if (tick > Grid.MAX_TICK) {
            over = true;
            break;
        }
        try tempo.append(arena, .{
            .tick = @intCast(tick),
            .tempo = .{ .qpm = @floatFromInt(seg.tempo) },
            .span = span,
        });
    }
    if (over) try diags.add(
        .tick_overflow,
        .err,
        span,
        "this module's walk reaches past the grid ceiling {d}; the tempo segments past it are " ++
            "dropped",
        .{Grid.MAX_TICK},
    );

    const h = module.header;
    const stated = (h.special & itf.model.special.highlight) != 0 and h.highlight_minor > 0;
    const beats: u16 = if (stated) h.highlight_major / h.highlight_minor else 0;
    // A highlight that does not divide into a meter tempura admits says
    // nothing about bars, and `[4 4]` is what every tracker shows.
    const n: u8 = if (beats >= 1 and beats <= 64) @intCast(beats) else 4;

    return .{
        .tempo = try seedTempo(arena, try mergeByTick(arena, Doc.TempoPoint, tempo.items), span),
        .meter = try arena.dupe(
            Doc.MeterPoint,
            &[_]Doc.MeterPoint{.{ .tick = 0, .n = n, .d = 4, .span = span }},
        ),
        .diags = diags,
        .arena = arena_state,
        .end = end: {
            const total = @as(i128, rowmap.total_ticks) * Grid.IT_TICK;
            break :end if (total > Grid.MAX_TICK) Grid.MAX_TICK else @intCast(total);
        },
        .rowmap = rowmap,
    };
}

/// Merge conductor points by tick — STABLE, so equal ticks keep the
/// order the tracks were read in, and the LAST of them wins (plan 03,
/// "Three conductors", rule 2).
fn mergeByTick(arena: Allocator, comptime T: type, points: []T) Error![]T {
    const Order = struct {
        fn before(_: void, x: T, y: T) bool {
            return x.tick < y.tick;
        }
    };
    std.mem.sort(T, points, {}, Order.before);

    var out: std.ArrayList(T) = .empty;
    for (points, 0..) |p, i| {
        if (i + 1 < points.len and points[i + 1].tick == p.tick) continue;
        try out.append(arena, p);
    }
    return out.toOwnedSlice(arena);
}

/// A conductor's table starts at tick 0 or it is not a map. A file with
/// no tempo event before its first note is playing at SMF's own default,
/// 120 quarter notes per minute, and saying so is not a guess.
fn seedTempo(arena: Allocator, points: []Doc.TempoPoint, span: Diag.Span) Error![]Doc.TempoPoint {
    if (points.len > 0 and points[0].tick == 0) return points;
    const out = try arena.alloc(Doc.TempoPoint, points.len + 1);
    out[0] = .{ .tick = 0, .tempo = .{ .us = 500_000 }, .span = span };
    @memcpy(out[1..], points);
    return out;
}

/// The same for the meter: a file with no time signature is in `[4 4]`,
/// which is what every sequencer shows it as.
fn seedMeter(arena: Allocator, points: []Doc.MeterPoint, span: Diag.Span) Error![]Doc.MeterPoint {
    if (points.len > 0 and points[0].tick == 0) return points;
    const out = try arena.alloc(Doc.MeterPoint, points.len + 1);
    out[0] = .{ .tick = 0, .n = 4, .d = 4, .span = span };
    @memcpy(out[1..], points);
    return out;
}

/// A head is this tier's when it is unqualified or carries the tier's
/// own namespace.
fn nsIs(ns: ?[]const u8, want: []const u8) bool {
    return ns == null or std.mem.eql(u8, ns.?, want);
}

/// Which origin form a head names, or null for any other head — the
/// origin reader's vocabulary, beside `Edge.ofHead` for relations.
fn originKind(head: []const u8) ?Doc.Origin.Kind {
    if (std.mem.eql(u8, head, "since")) return .since;
    if (std.mem.eql(u8, head, "progress")) return .progress;
    return null;
}

/// Find a kvpair child by key name. O(children), like pacer's.
fn kvNode(tree: *const Ast.Tree, children: []const NodeIndex, key: []const u8) ?NodeIndex {
    for (children) |c| {
        if (tree.tagOf(c) != .kvpair) continue;
        const kv = tree.kvpairHeader(c);
        if (std.mem.eql(u8, kv.key, key)) return kv.value;
    }
    return null;
}

/// Any numeric literal as f64, or null for a non-numeric tag.
fn readNumber(tree: *const Ast.Tree, idx: NodeIndex) ?f64 {
    return switch (tree.tagOf(idx)) {
        .number => tree.numberOf(idx),
        .number_i64 => @floatFromInt(tree.numberI64Of(idx)),
        .number_u64 => @floatFromInt(tree.numberU64Of(idx)),
        .number_with_unit => tree.numberWithUnitOf(idx).value,
        else => null,
    };
}

/// A tree span as the document's.
fn diagSpan(tree: *const Ast.Tree, node: NodeIndex) Diag.Span {
    const span = tree.spanOf(node);
    return .{ .start = span.start, .end = span.end };
}

/// A section's `:until` as the document keeps it: the literal as it was
/// written, or the relation. Null for a `:dur` section.
fn untilOf(read: SectionRead) ?Doc.SectionEnd {
    if (read.until_lit) |lit| return .{ .literal = lit };
    return switch (read.def.end) {
        .rel => |rel| .{ .relation = rel },
        else => null,
    };
}

/// A `:key true` flag. SJON carries a boolean in the TAG, not the data.
fn boolAt(tree: *const Ast.Tree, children: []const NodeIndex, key: []const u8) bool {
    const node = kvNode(tree, children, key) orelse return false;
    return tree.tagOf(node) == .boolean_true;
}

/// A position literal from a `number_with_unit` node, or null when the
/// slot holds something else (a bare number, a symbol, a form).
fn literalOf(tree: *const Ast.Tree, node: NodeIndex) ?Pos.Literal {
    if (tree.tagOf(node) != .number_with_unit) return null;
    const nu = tree.numberWithUnitOf(node);
    const unit = std.meta.stringToEnum(Pos.Unit, nu.unit) orelse return null;
    return .{ .value = nu.value, .unit = unit };
}

/// `:cc` as a curve lane spells it — one number, or `[msb lsb]` for a
/// 14-bit pair — or null when the key is absent or not one of those two
/// shapes. Read the same way for a bound lane's address and for a native
/// lane's own controller, so the two cannot disagree on a spelling.
fn ccAddress(tree: *const Ast.Tree, children: []const NodeIndex) ?Doc.SmfCurve {
    const node = kvNode(tree, children, "cc") orelse return null;
    if (tree.tagOf(node) == .vector) {
        const elems = tree.vectorElements(node);
        if (elems.len != 2) return null;
        return .{ .cc14 = .{
            narrow.orZero(u7, readNumber(tree, elems[0])),
            narrow.orZero(u7, readNumber(tree, elems[1])),
        } };
    }
    return .{ .cc = narrow.orZero(u7, readNumber(tree, node)) };
}

/// `:fps` as the header spells it — one integer (`25`), or an exact
/// `[num den]` pair (`[30000 1001]`) — or null when the key is absent.
/// The manifest's bounds and integer rules have already spoken by the
/// time the walk reads (a validated document cannot name a zero or a
/// decimal here), the `ccAddress` shape for the frame rate: read once,
/// so the document and every map the load derives cannot disagree.
fn frameRateOf(tree: *const Ast.Tree, children: []const NodeIndex) ?TimeMap.FrameRate {
    const node = kvNode(tree, children, "fps") orelse return null;
    if (tree.tagOf(node) == .vector) {
        const elems = tree.vectorElements(node);
        if (elems.len != 2) return null;
        return .{
            .num = narrow.orZero(u32, readNumber(tree, elems[0])),
            .den = narrow.orZero(u32, readNumber(tree, elems[1])),
        };
    }
    return .{ .num = narrow.orZero(u32, readNumber(tree, node)), .den = 1 };
}

/// `:range` as a curve lane spells it — `[lo hi]` — or null when the key
/// is absent or not a pair. Each end is `:repr f32` in the manifest and
/// narrowed as a keyframe's value is (`narrow.f32OrZero`).
fn rangeOf(tree: *const Ast.Tree, children: []const NodeIndex) ?[2]f32 {
    const node = kvNode(tree, children, "range") orelse return null;
    if (tree.tagOf(node) != .vector) return null;
    const elems = tree.vectorElements(node);
    if (elems.len != 2) return null;
    return .{
        narrow.f32OrZero(readNumber(tree, elems[0])),
        narrow.f32OrZero(readNumber(tree, elems[1])),
    };
}

/// Which of the four SMF surfaces a bound curve lane names — `:cc` (one
/// number or a 14-bit pair), else the first of `:bend`, `:pressure` and
/// `:velocity` set true — or null when it names none.
fn smfSurface(tree: *const Ast.Tree, children: []const NodeIndex) ?Doc.SmfCurve {
    if (ccAddress(tree, children)) |c| return c;
    if (boolAt(tree, children, "bend")) return .bend;
    if (boolAt(tree, children, "pressure")) return .pressure;
    if (boolAt(tree, children, "velocity")) return .velocity;
    return null;
}

/// `:column` as one of the three IT columns, or null when absent or not
/// one of them.
fn itColumn(tree: *const Ast.Tree, children: []const NodeIndex) ?Doc.ItColumn {
    const n = kvNode(tree, children, "column") orelse return null;
    if (tree.tagOf(n) != .symbol) return null;
    return std.meta.stringToEnum(Doc.ItColumn, tree.symbolText(n));
}

/// `:fx` as its one ASCII letter, or null when absent or not exactly one
/// character.
fn itFx(tree: *const Ast.Tree, children: []const NodeIndex) ?u8 {
    const n = kvNode(tree, children, "fx") orelse return null;
    if (tree.tagOf(n) != .string) return null;
    const t = tree.stringText(n);
    return if (t.len == 1) t[0] else null;
}

/// The most a note name's `#`/`b` run may move its letter: an octave.
/// Past it no spelling names a key a shorter one could not.
const max_accidental = 12;

/// `"C4"` is 60: a letter A-G, a run of `#` or `b` moving it at most an
/// octave, then the octave, which may be negative (`"C-1"` is 0). Total —
/// an unreadable spelling answers null and the caller says so with a
/// span.
///
/// Both numbers are bounded BEFORE the arithmetic, because the text is
/// the document's: `"C300000000"` overflowed `(octave + 1) * 12`. With
/// the accidental inside ±12, only octaves -2..10 can land on 0..127 at
/// all (`"C############-2"` is 0, `"Gbbbbbbbbbbbb10"` is 127), so any
/// other octave is null before it is multiplied.
fn parseNoteName(text: []const u8) ?u7 {
    if (text.len < 2) return null;
    const step: i32 = switch (std.ascii.toUpper(text[0])) {
        'C' => 0,
        'D' => 2,
        'E' => 4,
        'F' => 5,
        'G' => 7,
        'A' => 9,
        'B' => 11,
        else => return null,
    };
    var i: usize = 1;
    var accidental: i32 = 0;
    // Bounded by the text's length, and the running sum by the octave's
    // worth checked on every step.
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '#' => accidental += 1,
            'b' => accidental -= 1,
            else => break,
        }
        if (@abs(accidental) > max_accidental) return null;
    }
    if (i == text.len) return null;
    const octave = std.fmt.parseInt(i32, text[i..], 10) catch return null;
    if (octave < -2 or octave > 10) return null;
    const key = (octave + 1) * 12 + step + accidental;
    return if (key >= 0 and key <= 127) @intCast(key) else null;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

/// The smallest document every malformed fixture is built on: a header,
/// and the tempo and meter points a document with no conductor owes.
const preamble =
    \\(timeline)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0bar :sig [4 4])
    \\
;

/// Load `source` and require that `want` is among tempura's own
/// diagnostics. Prints the whole report when it is not, so a RED run
/// says what it got instead.
fn expectCode(source: [:0]const u8, want: Diag.Code) !void {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, source, null);
    defer res.deinit();

    for (res.diags.items()) |d| if (d.code == want) return;

    std.debug.print("\nexpected {t}, got {d} diagnostic(s):\n", .{ want, res.diags.items().len });
    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    std.debug.print("source:\n{s}\n", .{source});
    return error.ExpectedDiagnosticMissing;
}

/// Load `source` and require SILENCE — no SJON diagnostic, no tempura
/// one. A valid document must not make the bridge talk.
fn expectClean(source: [:0]const u8) !void {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, source, null);
    defer res.deinit();
    if (res.diags.items().len == 0) return;

    std.debug.print(
        "\nexpected a clean document, got {d} diagnostic(s):\n",
        .{res.diags.items().len},
    );
    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    std.debug.print("source:\n{s}\n", .{source});
    return error.UnexpectedDiagnostics;
}

test "fromSjon: the smallest document a timeline can be loads clean" {
    try expectClean(preamble);
}

test "fromSjon: a second (timeline …) is timeline_duplicate" {
    try expectCode(preamble ++ "(timeline :title \"again\")", .timeline_duplicate);
}

test "fromForest: the forest door walks exactly what fromSource walks" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    const source: [:0]const u8 =
        \\(timeline :title "doors" :length 2bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(lane :name a :kind curve
        \\  (keyframe :at 0q :value 0.0)
        \\  (keyframe :at 2bar :value 1.0))
    ;
    var direct = try fromSource(gpa, &schema, source, null);
    defer direct.deinit();
    var validated = try Schema.validate(gpa, &schema, source);
    defer validated.deinit();
    var sliced = try fromForest(gpa, &validated, source, validated.data_forest, null);
    defer sliced.deinit();
    try testing.expect(!direct.diags.hasErrors());
    try testing.expect(!sliced.diags.hasErrors());
    const toSjon = @import("toSjon.zig");
    const a = try toSjon.print(gpa, &direct.doc, &direct.map, .{});
    defer gpa.free(a);
    const b = try toSjon.print(gpa, &sliced.doc, &sliced.map, .{});
    defer gpa.free(b);
    try testing.expectEqualStrings(a, b);
}

test "fromSjon: no (timeline …), or one that is not first, is timeline_missing" {
    try expectCode(
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
    , .timeline_missing);
    try expectCode(
        \\(cue :name "early" :at 0q)
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
    , .timeline_missing);
}

test "fromSjon: no conductor and no tempo point at tick 0 is tempo_map_invalid" {
    try expectCode(
        \\(timeline)
        \\(meter-point :at 0bar :sig [4 4])
    , .tempo_map_invalid);
}

test "fromSjon: no conductor and no meter point at tick 0 is meter_map_invalid" {
    try expectCode(
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
    , .meter_map_invalid);
}

test "fromSjon: a conductor plus the document's own points is conductor_conflict" {
    try expectCode(
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(tempo-point :at 0q :qpm 120)
    , .conductor_conflict);
    try expectCode(
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(meter-point :at 0bar :sig [4 4])
    , .conductor_conflict);
}

test "fromSjon: a conducted document owes no tempo or meter point of its own" {
    // The other side of `conductor_conflict`: the tick-0 requirement is
    // what the conductor answers, so a conducted document with no points
    // is not doubly wrong.
    //
    // The claim is exactly that and no wider: this anchor's file is not
    // in anybody's hands, which is its own error since the by-reference
    // conductor was fixed — and it is the one the document gets.
    const gpa = testing.allocator;
    var res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.count(.tempo_map_invalid));
    try testing.expectEqual(@as(usize, 0), res.diags.count(.meter_map_invalid));
    try testing.expectEqual(@as(usize, 1), res.diags.items().len);
    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_unavailable));
}

test "fromSjon: an inline dump with no anchor before it is anchor_missing" {
    try expectCode(preamble ++ "(it/module :title \"orphan\")", .anchor_missing);
}

test "fromSjon: two dumps for one anchor is anchor_dump_duplicate" {
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(it/module :title "one")
        \\(it/module :title "two")
    , .anchor_dump_duplicate);
}

test "fromSjon: the positional pairing marks an anchor as carrying a dump" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(anchor :id one :kind it :file "one.it")
        \\(it/module :title "one")
        \\(anchor :id two :kind it :file "two.it")
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.count(.anchor_missing));
    try testing.expectEqual(@as(usize, 0), res.diags.count(.anchor_dump_duplicate));
    try testing.expect(res.doc.anchorById("one").?.inline_dump);
    try testing.expect(!res.doc.anchorById("two").?.inline_dump);
    // …and the dump is READ into the tier the anchor names — one tier,
    // paired with the anchor it follows and not with the one after it.
    try testing.expectEqual(@as(usize, 1), res.doc.it.len);
    try testing.expectEqualStrings("one", res.doc.it[0].anchor);
    try testing.expectEqual(@as(usize, 0), res.doc.midi.len);
}

test "fromSjon: address keys that do not fit the anchor's kind are address_invalid" {
    // An IT anchor addressed the SMF way.
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name kick :kind notes :from song :track 1 :ch 3)
    , .address_invalid);
    // An SMF anchor addressed the IT way.
    try expectCode(preamble ++
        \\(anchor :id song :kind smf :file "x.mid")
        \\(lane :name kick :kind notes :from song :channel 3)
    , .address_invalid);
    // An SMF anchor with no address at all.
    try expectCode(preamble ++
        \\(anchor :id song :kind smf :file "x.mid")
        \\(lane :name kick :kind notes :from song)
    , .address_invalid);
    // An IT anchor with no :channel.
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name kick :kind notes :from song)
    , .address_invalid);
}

test "fromSjon: a bound SMF lane's :ch is one channel or a set of them" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(lane :name kit :kind notes :from file :track 2 :ch [1 2])
        \\(lane :name one :kind notes :from file :track 2 :ch [3])
        \\(lane :name high :kind notes :from file :track 2 :ch [16 10])
    , null);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 0), res.diags.items().len);

    // `[1 2]` is bits 0 and 1; `[3]` is exactly `:ch 3`; order in the
    // vector is nothing, the set is what is kept.
    try testing.expect(
        res.doc.lanes[0].binding.?.address.smf.ch.eql(Doc.Channels.single(0).with(1)),
    );
    try testing.expect(res.doc.lanes[1].binding.?.address.smf.ch.eql(.single(2)));
    try testing.expect(
        res.doc.lanes[2].binding.?.address.smf.ch.eql(Doc.Channels.single(9).with(15)),
    );

    // A set with nothing in it, or with a channel twice, is not an
    // address.
    try expectCode(preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(lane :name kit :kind notes :from file :track 2 :ch [])
    , .address_invalid);
    try expectCode(preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(lane :name kit :kind notes :from file :track 2 :ch [2 2])
    , .address_invalid);
    // …and a NATIVE lane's `:ch` is its notes' default, which a set
    // cannot be.
    try expectCode(preamble ++
        \\(lane :name kit :kind notes :ch [1 2]
        \\  (note :at 0bar :dur 1q :key 36))
    , .address_invalid);
    try expectClean(preamble ++
        \\(lane :name kit :kind notes :ch 2
        \\  (note :at 0bar :dur 1q :key 36))
    );
}

test "fromSjon: the two addresses that do fit read back as the wire values" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name drum :kind notes :from file :track 2 :ch 10 :key "C4")
        \\(lane :name mod :kind curve :from file :track 2 :ch 1 :cc [1 33])
        \\(lane :name vol :kind curve :from song :channel 5 :column fx :fx "M")
    , null);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 0), res.diags.items().len);

    const drum = res.doc.lanes[0].binding.?.address.smf;
    try testing.expectEqual(@as(u16, 2), drum.track);
    try testing.expect(drum.ch.eql(.single(9))); // :ch 10 is 9 on the wire
    try testing.expectEqual(@as(u7, 60), drum.key.?); // "C4"

    const mod = res.doc.lanes[1].binding.?.address.smf;
    try testing.expectEqual([2]u7{ 1, 33 }, mod.curve.?.cc14);

    const vol = res.doc.lanes[2].binding.?.address.it;
    try testing.expectEqual(@as(u6, 4), vol.channel); // :channel 5 is 4
    try testing.expectEqual(Doc.ItColumn.fx, vol.column.?);
    try testing.expectEqual(@as(u8, 'M'), vol.fx.?);
}

test "fromSjon: a bound lane with children is bound_lane_has_content" {
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name kick :kind notes :from song :channel 3
        \\  (note :at 0q :dur 1q :key 36))
    , .bound_lane_has_content);
}

test "fromSjon: a query or formula lane that binds is bound_kind_invalid" {
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name hats :kind query :from song :query (euclid 3 8 1))
    , .bound_kind_invalid);
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name pulse :kind formula :from song :expr (sin beat))
    , .bound_kind_invalid);
}

test "fromSjon: two notes on one key overlapping in one lane are note_overlap" {
    try expectCode(preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 0q :dur 2q :key 36)
        \\  (note :at 1q :dur 2q :key 36))
    , .note_overlap);
}

test "fromSjon: notes that touch, or sit on different keys, do not overlap" {
    try expectClean(preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 0q :dur 1q :key 36)
        \\  (note :at 1q :dur 1q :key 36)
        \\  (note :at 0q :dur 2q :key 38))
    );
}

test "fromSjon: a clip on a phrase with no lane of that name is clip_lane_missing" {
    try expectCode(preamble ++
        \\(lane :name flash :kind notes
        \\  (clip :at 0q :phrase fill))
        \\(phrase :name fill :length 1bar
        \\  (lane :name glow
        \\    (note :at 0q :dur 1q :key 36)))
    , .clip_lane_missing);
}

test "fromSjon: a clip inside a phrase's lane is clip_nested" {
    try expectCode(preamble ++
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (clip :at 0q :phrase fill)))
    , .clip_nested);
}

test "fromSjon: :from inside a phrase's lane is phrase_lane_bound" {
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash :from song :channel 3))
    , .phrase_lane_bound);
}

test "fromSjon: an events lane reads its points and a place reads its binds" {
    const gpa = testing.allocator;
    var res = try load(gpa, preamble ++
        \\(lane :name shot :kind curve :target stageLook
        \\  (keyframe :at 0b :value 0 :ease hold))
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events
        \\    (event :at 0b)
        \\    (event :at 4b))
        \\  (lane :name return-home :kind curve
        \\    (keyframe :at 0b :value 0 :ease hold)))
        \\(place :phrase jump :at 16b :repeat 3
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
        \\  (bind :lane return-home :target recall))
        \\(lane :name rest :kind curve :target calm
        \\  (keyframe :at 0b :value 0))
    , null);
    defer res.deinit();
    try expectSilence(&res);
    const d = &res.doc;

    // The events lane lives in the phrase, its points read through the
    // same position reader a note's `:at` uses.
    try testing.expectEqual(@as(usize, 1), d.phrases.len);
    const launch = d.phrases[0].lanes[0];
    try testing.expectEqual(Doc.LaneKind.events, launch.kind);
    try testing.expectEqual(@as(usize, 2), launch.events.len);
    try testing.expectEqual(@as(i64, 0), launch.events[0].at);
    try testing.expectEqual(try beatTick(4), launch.events[1].at);
    try testing.expect(launch.events[1].at_rel == null);

    // The placement, its lane offset (one root lane precedes it) and its
    // binds, in order.
    try testing.expectEqual(@as(usize, 1), d.places.len);
    const p = d.places[0];
    try testing.expectEqualStrings("jump", p.phrase);
    try testing.expectEqual(try beatTick(16), p.at);
    try testing.expectEqual(@as(u32, 3), p.repeat);
    try testing.expectEqual(@as(u32, 1), p.lane_offset);
    try testing.expectEqual(@as(usize, 2), p.binds.len);
    try testing.expectEqualStrings("launch", p.binds[0].lane);
    try testing.expectEqualStrings("jumpPacket", p.binds[0].target);
    try testing.expectEqual(Doc.EventOutput.packet, p.binds[0].output.?);
    try testing.expectEqual(@as(u3, 4), p.binds[0].idle.?.ncomp);
    try testing.expectEqual(@as(f32, -1), p.binds[0].idle.?.value[1]);
    try testing.expectEqualStrings("return-home", p.binds[1].lane);
    try testing.expectEqualStrings("recall", p.binds[1].target);
    try testing.expect(p.binds[1].output == null);
    try testing.expect(p.binds[1].idle == null);
}

test "fromSjon: a place reads :at as a relation, and :idle as a scalar or a vector" {
    const gpa = testing.allocator;
    var res = try load(gpa, preamble ++
        \\(section :name chorus :at 24b :dur 8b)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b))
        \\  (lane :name age :kind events (event :at 0b)))
        \\(place :phrase jump :at (start chorus -1b) :repeat 2
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
        \\  (bind :lane age :target jumpAge :output age :idle -1))
    , null);
    defer res.deinit();
    try expectSilence(&res);

    const p = res.doc.places[0];
    try testing.expectEqual(try beatTick(23), p.at);
    try testing.expectEqual(Doc.Edge.start, p.at_rel.?.edge);
    try testing.expectEqualStrings("chorus", p.at_rel.?.target);
    try testing.expectEqual(Doc.EventOutput.age, p.binds[1].output.?);
    try testing.expectEqual(@as(u3, 1), p.binds[1].idle.?.ncomp);
    try testing.expectEqual(@as(f32, -1), p.binds[1].idle.?.value[0]);
}

test "fromSjon: a place's lane_offset counts the (lane …) roots before it" {
    const gpa = testing.allocator;
    var res = try load(gpa, preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(lane :name first :kind curve (keyframe :at 0b :value 0))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
        \\(lane :name second :kind curve (keyframe :at 0b :value 0))
        \\(place :phrase jump :at 8b
        \\  (bind :lane launch :target jumpAge :output age :idle -1))
    , null);
    defer res.deinit();
    try expectSilence(&res);

    try testing.expectEqual(@as(usize, 2), res.doc.places.len);
    try testing.expectEqual(@as(u32, 1), res.doc.places[0].lane_offset);
    try testing.expectEqual(@as(u32, 2), res.doc.places[1].lane_offset);
}

test "fromSjon: an events lane at the timeline's root is events_lane_unplaced" {
    const gpa = testing.allocator;
    const source = preamble ++
        \\(lane :name launch :kind events (event :at 0b))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try expectDiag(
        &res,
        .events_lane_unplaced,
        0,
        source,
        "(lane :name launch :kind events (event :at 0b))",
        "the events lane 'launch' is at the timeline's root; point events write through the " ++
            "target a (place …) binds them to, so this lane writes nothing",
    );
    // The lane is still read, total walk included.
    try testing.expectEqual(@as(usize, 1), res.doc.lanes.len);
    try testing.expectEqual(@as(usize, 1), res.doc.lanes[0].events.len);
}

test "fromSjon: children that disagree with the lane's kind are lane_children_mixed" {
    const gpa = testing.allocator;
    const events_with_note = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events
        \\    (note :at 0q :dur 1q :key 36)))
    ;
    var a = try load(gpa, events_with_note, null);
    defer a.deinit();
    try expectDiag(
        &a,
        .lane_children_mixed,
        0,
        events_with_note,
        "(note :at 0q :dur 1q :key 36)",
        "an events lane holds only (event …) children, and this one is a note",
    );

    const notes_with_event = preamble ++
        \\(lane :name flash :kind notes
        \\  (event :at 0b))
    ;
    var b = try load(gpa, notes_with_event, null);
    defer b.deinit();
    try expectDiag(
        &b,
        .lane_children_mixed,
        0,
        notes_with_event,
        "(event :at 0b)",
        "an event is content only an events lane holds, and this is a notes lane",
    );

    // The first offending child is the one reported, not every one.
    const both = preamble ++
        \\(lane :name flash :kind notes
        \\  (event :at 0b)
        \\  (event :at 4b))
    ;
    var c = try load(gpa, both, null);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 1), c.diags.count(.lane_children_mixed));
}

test "fromSjon: an event's :at inside a phrase takes no relation" {
    // The same position reader a note's `:at` uses: inside a phrase a
    // relation has nothing to land on, phrase positions being local to
    // phrase zero.
    try expectCode(preamble ++
        \\(section :name close :at 16b :dur 1b)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at (start close))))
    , .relation_invalid);
}

test "fromSjon: a placement's whole window counts toward :length" {
    // `contentEnd` is plan 02's `:length` default: a placement counts as
    // a clip does — `at + phrase.length × repeat`, whether or not the
    // phrase's lanes carry anything that sounds.
    const gpa = testing.allocator;
    var res = try load(gpa, preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 16b :repeat 3
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    , null);
    defer res.deinit();
    try expectSilence(&res);

    try testing.expectEqual(try beatTick(40), contentEnd(&res.doc));
    // The default length rounds up to a bar; 40b is ten `[4 4]` bars.
    try testing.expectEqual(try beatTick(40), res.map.length);

    // A `:repeat 0` the manifest refused still floors at one play.
    const zero = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 17b :repeat 0
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    ;
    var z = try load(gpa, zero, null);
    defer z.deinit();
    try testing.expectEqual(try beatTick(25), contentEnd(&z.doc));
}

test "fromSjon: a bind naming no lane of the phrase is bind_lane_missing" {
    const gpa = testing.allocator;
    const source = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane ghost :target jumpPacket :output packet :idle [0 -1 0 -1]))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();
    try expectDiag(
        &res,
        .bind_lane_missing,
        0,
        source,
        "(bind :lane ghost :target jumpPacket :output packet :idle [0 -1 0 -1])",
        "phrase jump has no lane named ghost, so this bind places nothing",
    );
}

test "fromSjon: an unbound phrase lane, and a lane bound twice, are bind_lane_count" {
    const gpa = testing.allocator;
    const unbound = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name a :kind curve (keyframe :at 0b :value 0))
        \\  (lane :name b :kind curve (keyframe :at 0b :value 0)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane a :target zoom))
    ;
    var one = try load(gpa, unbound, null);
    defer one.deinit();
    try expectDiag(
        &one,
        .bind_lane_count,
        0,
        unbound,
        "(place :phrase jump :at 0b\n  (bind :lane a :target zoom))",
        "phrase jump has a lane b that this placement does not bind; every lane of a placed " ++
            "phrase is bound",
    );

    const twice = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name a :kind curve (keyframe :at 0b :value 0)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane a :target zoom)
        \\  (bind :lane a :target zoom))
    ;
    var two = try load(gpa, twice, null);
    defer two.deinit();
    try expectDiag(
        &two,
        .bind_lane_count,
        0,
        twice,
        "(bind :lane a :target zoom)",
        "lane a is bound to zoom twice by this placement; one lane writes one target once",
    );
}

test "fromSjon: a bind of a computed phrase lane is bind_lane_kind" {
    const gpa = testing.allocator;
    const source = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name f :kind formula :expr (sin beat)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane f :target fade))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();
    try expectDiag(
        &res,
        .bind_lane_kind,
        0,
        source,
        "(bind :lane f :target fade)",
        "phrase lane f is a computed formula lane, and a placement places lanes with content, " ++
            "never a computed one",
    );
}

test "fromSjon: an events bind owes :output and :idle, and another lane's bind owes neither" {
    const gpa = testing.allocator;
    const no_output = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :idle [0 -1 0 -1]))
    ;
    var a = try load(gpa, no_output, null);
    defer a.deinit();
    try expectDiag(
        &a,
        .bind_output_invalid,
        0,
        no_output,
        "(bind :lane launch :target jumpPacket :idle [0 -1 0 -1])",
        "the bind of lane launch names no :output; an events lane writes a trigger, whose " ++
            "output is packet or age",
    );

    const no_idle = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet))
    ;
    var b = try load(gpa, no_idle, null);
    defer b.deinit();
    try expectDiag(
        &b,
        .bind_output_invalid,
        0,
        no_idle,
        "(bind :lane launch :target jumpPacket :output packet)",
        "the bind of lane launch names no :idle; the target holds this value before the first " ++
            "event",
    );

    const curve_output = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name a :kind curve (keyframe :at 0b :value 0)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane a :target zoom :output packet :idle [0 -1 0 -1]))
    ;
    var c = try load(gpa, curve_output, null);
    defer c.deinit();
    try expectDiag(
        &c,
        .bind_output_invalid,
        0,
        curve_output,
        "packet",
        "the bind of lane a places a curve lane, and only an events lane's bind carries " ++
            ":output",
    );
    try expectDiag(
        &c,
        .bind_output_invalid,
        1,
        curve_output,
        "[0 -1 0 -1]",
        "the bind of lane a places a curve lane, and only an events lane's bind carries " ++
            ":idle",
    );

    const age_vector = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpAge :output age :idle [0 -1]))
    ;
    var d = try load(gpa, age_vector, null);
    defer d.deinit();
    try expectDiag(
        &d,
        .bind_output_invalid,
        0,
        age_vector,
        "[0 -1]",
        "an age output writes one lane, so its :idle is one number; this one has 2 components",
    );
}

test "fromSjon: an idle whose width is not the target's arity is bind_arity_mismatch" {
    const gpa = testing.allocator;
    const declared = preamble ++
        \\(target :name jumpPacket :arity 4)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0]))
    ;
    var a = try load(gpa, declared, null);
    defer a.deinit();
    try expectDiag(
        &a,
        .bind_arity_mismatch,
        0,
        declared,
        "[0 -1 0]",
        "the target jumpPacket declares arity 4, and this :idle has 3 components",
    );

    const undeclared = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0]))
    ;
    var b = try load(gpa, undeclared, null);
    defer b.deinit();
    try expectDiag(
        &b,
        .bind_arity_mismatch,
        0,
        undeclared,
        "[0 -1 0]",
        "the document does not declare the target jumpPacket, so its :idle must have four " ++
            "components; this one has 3",
    );

    const age_wide = preamble ++
        \\(target :name jumpAge :arity 4)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpAge :output age :idle -1))
    ;
    var c = try load(gpa, age_wide, null);
    defer c.deinit();
    try expectDiag(
        &c,
        .bind_arity_mismatch,
        0,
        age_wide,
        "-1",
        "the target jumpAge declares arity 4, and an age output needs a scalar target",
    );
}

test "fromSjon: two curve writers on one target, and two event triggers, are place_writer_conflict" {
    const gpa = testing.allocator;
    const curves = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name a :kind curve (keyframe :at 0b :value 0)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane a :target zoom))
        \\(place :phrase jump :at 8b
        \\  (bind :lane a :target zoom))
    ;
    var a = try load(gpa, curves, null);
    defer a.deinit();
    try expectDiag(
        &a,
        .place_writer_conflict,
        0,
        curves,
        "(bind :lane a :target zoom)", // the SECOND one
        "target zoom already has a curve writer from the bind of lane a; two curve writers on " ++
            "one target fight, and the later write wins",
    );

    const events = preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
        \\(place :phrase jump :at 8b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    ;
    var b = try load(gpa, events, null);
    defer b.deinit();
    try expectDiag(
        &b,
        .place_writer_conflict,
        0,
        events,
        "(bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])", // second
        "target jumpPacket already has a trigger from the bind of lane launch; a second event " ++
            "bind would fight it, and the later write wins",
    );

    const native = preamble ++
        \\(lane :name launch :kind notes :target jumpPacket
        \\  (note :at 0q :dur 1q :key 36))
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    ;
    var c = try load(gpa, native, null);
    defer c.deinit();
    try expectDiag(
        &c,
        .place_writer_conflict,
        0,
        native,
        "(bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])",
        "target jumpPacket already has a trigger from the native notes lane launch; a second " ++
            "event bind would fight it, and the later write wins",
    );
}

test "fromSjon: one lane bound to two different targets is legal" {
    // The packet and the age of one schedule: a lane may drive several
    // targets, and only a repeated (lane, target) pair is a duplicate.
    try expectClean(preamble ++
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
        \\  (bind :lane launch :target jumpAge :output age :idle -1))
    );
}

test "fromSjon: a pass-through (transport …) or (tempo …) is passthrough_conducts" {
    try expectCode(
        preamble ++ "(transport :bpm 120 :meter [4 4] :dur 16bar)",
        .passthrough_conducts,
    );
    try expectCode(preamble ++ "(tempo :at 0b :bpm 140)", .passthrough_conducts);
}

test "fromSjon: a (scene …) under a section's name is scene_duplicate" {
    try expectCode(preamble ++
        \\(section :name intro :at 0bar :dur 16bar)
        \\(scene :name intro :at 0b :dur 4b)
    , .scene_duplicate);
}

test "fromSjon: a quoted pacer scene name is the same name as a section's" {
    // pacer types a scene's `:name` as a string, so the two spellings of
    // one name collide and the export would emit two scenes called the
    // same thing.
    try expectCode(preamble ++
        \\(section :name intro :at 0bar :dur 16bar)
        \\(scene :name "intro" :at 0b :dur 4b)
    , .scene_duplicate);
}

test "fromSjon: a scene under a name no section uses passes through in peace" {
    try expectClean(preamble ++
        \\(section :name intro :at 0bar :dur 16bar)
        \\(scene :name outro :at 0b :dur 4b)
    );
}

test "fromSjon: a negative position is position_negative" {
    try expectCode(preamble ++ "(cue :name \"before\" :at -1q)", .position_negative);
}

test "fromSjon: seconds on a tempo or meter point is unit_required" {
    try expectCode(
        \\(timeline)
        \\(tempo-point :at 0s :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
    , .unit_required);
    try expectCode(
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0s :sig [4 4])
    , .unit_required);
}

test "fromSjon: :fps reaches the document and the map" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline :fps [30000 1001])
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(lane :name flash :kind notes
        \\  (note :at 1f :dur 1q :key 38))
    , null);
    defer res.deinit();

    // The authored rate on the document… (the note's `1f` is off-grid at
    // 120 qpm, so one `frame_inexact` warning rides along — the floored
    // tick stands, and the document is still clean of errors).
    try testing.expectEqual(
        @as(?TimeMap.FrameRate, .{ .num = 30000, .den = 1001 }),
        res.doc.frame_rate,
    );
    // …and, with an `f` position written, on the map the load answers
    // with — `wrote` included, which is the printer's per-document rule.
    try testing.expect(res.doc.wrote_frames);
    try testing.expectEqual(
        @as(?TimeMap.Frames, .{ .rate = .{ .num = 30000, .den = 1001 }, .wrote = true }),
        res.map.frames,
    );
    try testing.expectEqual(@as(usize, 1), res.diags.count(.frame_inexact));
    try testing.expect(!res.diags.hasErrors());

    // The integer spelling is den 1, and a rate with no `f` position
    // written is harmless: no diagnostic at all, `wrote` stays false.
    var plain = try fromSource(gpa, &schema,
        \\(timeline :fps 25)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
    , null);
    defer plain.deinit();
    try testing.expectEqual(
        @as(?TimeMap.FrameRate, .{ .num = 25, .den = 1 }),
        plain.doc.frame_rate,
    );
    try testing.expect(!plain.doc.wrote_frames);
    try testing.expectEqual(
        @as(?TimeMap.Frames, .{ .rate = .{ .num = 25, .den = 1 }, .wrote = false }),
        plain.map.frames,
    );
    try testing.expectEqual(@as(usize, 0), plain.diags.items().len);
}

test "fromSjon: an f literal with no :fps is frame_rate_missing, the note not placed" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0q :sig [4 4])
        \\(lane :name flash :kind notes
        \\  (note :at 25f :dur 1q :key 38))
    , null);
    defer res.deinit();

    // The value the caller asked for is not usable as asked for: an ERR
    // (not a warning), with its own words; the note is not placed; the
    // document still loads.
    const got = res.diags.items();
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(Diag.Code.frame_rate_missing, got[0].code);
    try testing.expectEqual(Diag.Severity.err, got[0].severity);
    try testing.expectEqualStrings(
        "this document declares no :fps, so a frame position cannot resolve",
        got[0].message,
    );
    try testing.expectEqual(@as(usize, 0), res.doc.lanes[0].notes.len);
}

test "fromSjon: a tempo or meter point is never placed in frames" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // The manifest refuses the unit (`unit_not_allowed`, SJON's own
    // words, carried as `sjon_diagnostic`); tempura restates the rule
    // beside its seconds twin, in its own vocabulary, with the span of
    // the offending literal.
    var res = try fromSource(gpa, &schema,
        \\(timeline :fps 25)
        \\(tempo-point :at 25f :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
    , null);
    defer res.deinit();
    var seen = false;
    for (res.diags.items()) |d| {
        if (d.code != .unit_required) continue;
        try testing.expectEqualStrings(
            "a tempo or meter point is never placed in frames: frames are counted through the " ++
                "tempo map, which these forms define",
            d.message,
        );
        seen = true;
    }
    try testing.expect(seen);
    // The point is refused before it is placed, so the map says what a
    // document with no tempo point at tick 0 always says.
    try testing.expectEqual(@as(usize, 1), res.diags.count(.tempo_map_invalid));
}

test "fromSjon: a note name that will not read is note_key_invalid" {
    // The manifest types `:key`'s string arm and says the spelling is
    // checked host-side, so the code is tempura's own and the message
    // names the octave it could not read.
    try expectCode(preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 0q :dur 1q :key "H9"))
    , .note_key_invalid);
}

test "fromSjon: two lanes of one name are lane_duplicate" {
    try expectCode(preamble ++
        \\(lane :name flash :kind notes)
        \\(lane :name flash :kind curve)
    , .lane_duplicate);
    // A phrase's lane shares the placing lane's name by design, and is a
    // different namespace.
    try expectClean(preamble ++
        \\(lane :name flash :kind notes
        \\  (clip :at 0q :phrase fill))
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (note :at 0q :dur 1q :key 38)))
    );
}

test "fromSjon: a bound SMF curve lane names one of the four surfaces" {
    // The manifest's group is at-most-one (a NATIVE curve lane addresses
    // nothing); the at-least-one half needs the anchor's kind and is
    // therefore host-side.
    try expectCode(preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(lane :name mod :kind curve :from file :track 1 :ch 1)
    , .address_invalid);
    // With a surface it is fine, and a bound NOTES lane never needed one.
    try expectClean(preamble ++
        \\(anchor :id file :kind smf :file "x.mid")
        \\(lane :name mod :kind curve :from file :track 1 :ch 1 :bend true)
        \\(lane :name drum :kind notes :from file :track 1 :ch 10)
    );
}

test "fromSjon: a duration is measured from its own :at, across a meter change" {
    // Plan 03, "Positions": a duration is a position measured from the
    // form's own `:at`. Bars 0 and 1 are [3 4]; bar 2 on is [4 4].
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 2bar :sig [4 4])
        \\(section :name intro :at 0bar :dur 1bar)
        \\(section :name drop :at 2bar :dur 1bar)
        \\(lane :name flash :kind notes
        \\  (note :at 2bar :dur 1bar :key 36))
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    // Three quarters in the first bar…
    try testing.expectEqual(@as(i64, 3 * Grid.TPQ), res.doc.sections[0].dur);
    // …and FOUR in the third, which counting from the origin got wrong.
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), res.doc.sections[1].dur);
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), res.doc.lanes[0].notes[0].dur);
}

test "fromSjon: an s duration is wall-clock from its own :at" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // 120 quarter notes per minute to bar 1, then 240: a second is two
    // quarters in the first segment and four in the second.
    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(tempo-point :at 4q :qpm 240)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name a :at 0bar :dur 1s)
        \\(section :name b :at 1bar :dur 1s)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(i64, 2 * Grid.TPQ), res.doc.sections[0].dur);
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), res.doc.sections[1].dur);
}

test "fromSjon: a position past the grid ceiling is tick_overflow" {
    try expectCode(preamble ++ "(cue :name \"far\" :at 1e30q)", .tick_overflow);
}

test "fromSjon: a meter change off a bar line is meter_off_bar" {
    try expectCode(
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(meter-point :at 1q :sig [3 4])
    , .meter_off_bar);
}

test "fromSjon: a resolver that cannot read an anchor says anchor_unavailable" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const table: Resolver.Memory = .{ .entries = &.{} };
    var res = try fromSource(
        gpa,
        &schema,
        preamble ++ "(anchor :id song :kind it :file \"absent.it\")",
        Resolver.memory(&table),
    );
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_unavailable));
    try testing.expect(!res.doc.anchors[0].resolved);
}

test "fromSjon: with no resolver a by-reference anchor is recorded, unresolved and silent" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(anchor :id song :kind it :file "absent.it")
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expect(!res.doc.anchors[0].resolved);
    try testing.expect(!res.doc.anchors[0].inline_dump);
}

test "fromSjon: bytes that disagree with :size / :sha256 are anchor_mismatch" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const table: Resolver.Memory = .{ .entries = &.{
        .{ .path = "x.it", .bytes = "IMPMbytes" },
    } };
    var res = try fromSource(
        gpa,
        &schema,
        preamble ++
            \\(anchor :id song :kind it :file "x.it" :size 3 :sha256 "9f2a00000000000000000000000000000000000000000000000000000000abcd")
        ,
        Resolver.memory(&table),
    );
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
    try testing.expect(!res.doc.anchors[0].resolved);
}

test "fromSjon: an anchor with no :size / :sha256 is anchor_mismatch once its bytes are read" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const table: Resolver.Memory = .{ .entries = &.{
        .{ .path = "x.it", .bytes = "IMPMbytes" },
    } };
    var res = try fromSource(
        gpa,
        &schema,
        preamble ++ "(anchor :id song :kind it :file \"x.it\")",
        Resolver.memory(&table),
    );
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
}

test "fromSjon: bytes that match are honoured and the anchor is resolved" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const bytes = "IMPMbytes";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&digest});

    const source = try std.fmt.allocPrintSentinel(gpa, preamble ++
        \\(anchor :id song :kind it :file "x.it" :size {d} :sha256 "{s}")
    , .{ bytes.len, hex[0..] }, 0);
    defer gpa.free(source);

    const table: Resolver.Memory = .{ .entries = &.{.{ .path = "x.it", .bytes = bytes }} };
    var res = try fromSource(gpa, &schema, source, Resolver.memory(&table));
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expect(res.doc.anchors[0].resolved);
}

test "fromSjon: SJON's own complaints ride across as sjon_diagnostic" {
    // A cross-ref to an anchor no form declares is SJON's `not_cross_ref`
    // and stays SJON's — tempura never re-spells a rule the manifest
    // already says.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name kick :kind notes :from nowhere :channel 3)
    , null);
    defer res.deinit();

    try testing.expect(res.diags.count(.sjon_diagnostic) > 0);
    var found = false;
    for (res.diags.items()) |d| {
        const names_nowhere = std.mem.indexOf(u8, d.message, "nowhere") != null;
        if (d.code == .sjon_diagnostic and names_nowhere) found = true;
    }
    try testing.expect(found);
}

test "fromSjon: :length is the authored spelling AND the resolved tick" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline :title "impulsos" :length 128bar :end loop)
        \\(tempo-point :at 0q :qpm 125)
        \\(meter-point :at 0bar :sig [4 4])
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqualStrings("impulsos", res.doc.title.?);
    try testing.expectEqual(TimeMap.End.loop, res.doc.end);
    try testing.expectEqual(@as(i64, 128 * 4 * Grid.TPQ), res.doc.length.?);
    try testing.expectEqual(Pos.Unit.bar, res.doc.length_lit.?.unit);
    try testing.expectEqual(@as(f64, 128), res.doc.length_lit.?.value);
    try testing.expectEqual(@as(i64, 128 * 4 * Grid.TPQ), res.map.length);
}

test "fromSjon: an omitted :length is the last event rounded UP to a bar" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // The last note ends at 5 quarters, which is one quarter into bar 1
    // of [4 4] — so the length is bar 2, not bar 1 and not 5q.
    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 4q :dur 1q :key 36))
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expect(res.doc.length == null);
    try testing.expectEqual(@as(i64, 2 * 4 * Grid.TPQ), res.map.length);
}

test "fromSjon: an event that lands exactly on a bar line rounds to itself" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 0q :dur 8q :key 36))
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(i64, 2 * 4 * Grid.TPQ), res.map.length);
}

test "fromSjon: a clip's window reaches the length default through its phrase" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // One bar of phrase, placed at bar 2 and repeated twice: the last
    // thing the timeline holds ends at bar 4.
    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name flash :kind notes
        \\  (clip :at 2bar :phrase fill :repeat 2))
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (note :at 0q :dur 1q :key 38)))
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(i64, 4 * 4 * Grid.TPQ), res.map.length);
}

test "fromSjon: the document with nothing in it has length 0" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble, null);
    defer res.deinit();
    try testing.expectEqual(@as(i64, 0), res.map.length);
}

test "fromSjon: positions resolve through the document's own map" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // [3 4] to bar 2, then [4 4]: bar 2 is at 6 quarters and `8b` is
    // beat 8, which is bar 2 plus 2 beats (beats 0..5 are in the two
    // [3 4] bars), at 8 quarters.
    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 2bar :sig [4 4])
        \\(cue :name "bar 2" :at 2bar)
        \\(cue :name "beat 8" :at 8b)
        \\(cue :name "second 1" :at 1s)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(i64, 6 * Grid.TPQ), res.doc.cues[0].at);
    try testing.expectEqual(@as(i64, 8 * Grid.TPQ), res.doc.cues[1].at);
    // 120 quarter notes per minute: one second is two quarters.
    try testing.expectEqual(@as(i64, 2 * Grid.TPQ), res.doc.cues[2].at);
}

test "fromSjon: a meter point's :at counts through the meters before it" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 4bar :sig [4 4])
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    // Four bars of [3 4] is twelve quarters — not sixteen.
    try testing.expectEqual(@as(i64, 12 * Grid.TPQ), res.doc.meter[1].tick);
}

test "fromSjon: the tempo point's authored spelling survives" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 125)
        \\(tempo-point :at 64bar :us 400000)
        \\(meter-point :at 0bar :sig [4 4])
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(Doc.Spelling.qpm, Doc.spellingOf(res.doc.tempo[0]));
    try testing.expectEqual(@as(f64, 125), res.doc.tempo[0].tempo.qpm);
    try testing.expectEqual(Doc.Spelling.us, Doc.spellingOf(res.doc.tempo[1]));
    try testing.expectEqual(@as(u32, 400_000), res.doc.tempo[1].tempo.us);
}

test "fromSjon: a lane's :target defaults to its own :name" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0q :value 0.2))
        \\(lane :name flash :kind notes :target strobe)
    , null);
    defer res.deinit();

    try testing.expectEqualStrings("glow", res.doc.lanes[0].target);
    try testing.expectEqualStrings("strobe", res.doc.lanes[1].target);
    // And an omitted `:ease` is the manifest's `linear`.
    try testing.expectEqualStrings("linear", res.doc.lanes[0].keyframes[0].ease_src);
}

test "fromSjon: :ease, :query and :expr keep their source text whole" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0q :value [0.1 0.2 0.3] :ease (spring :damping 0.5)))
        \\(lane :name hats :kind query :query (euclid 3 8 1))
        \\(lane :name pulse :kind formula :expr (sin (* beat 6.2832)))
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqualStrings("(spring :damping 0.5)", res.doc.lanes[0].keyframes[0].ease_src);
    try testing.expectEqual(@as(u3, 3), res.doc.lanes[0].keyframes[0].ncomp);
    try testing.expectEqualStrings("(euclid 3 8 1)", res.doc.lanes[1].query_src.?);
    try testing.expectEqualStrings("(sin (* beat 6.2832))", res.doc.lanes[2].expr_src.?);
}

test "fromSjon: what the tree reports for heads inside a walk-opaque :expr" {
    // The origin reader walks the `:expr` value's TREE, and the slot is
    // `:walk-opaque`: the validator and the lowering pass never descend
    // into it. This pins what a nested form looks like after that — its
    // head exactly as written, no namespace, children in source order —
    // before `readExpr` depends on it.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source = preamble ++
        \\(lane :name pulse :kind formula :expr (+ 17 (since (start close))))
    ;
    var validated = try Schema.validate(gpa, &schema, source);
    defer validated.deinit();
    const tree = &validated.tree;

    var found = false;
    for (validated.data_forest) |root| {
        if (tree.tagOf(root) != .form) continue;
        const lane = tree.formHeader(root);
        if (!std.mem.eql(u8, lane.head, "lane")) continue;
        for (lane.children) |child| {
            if (tree.tagOf(child) != .kvpair) continue;
            const kv = tree.kvpairHeader(child);
            if (!std.mem.eql(u8, kv.key, "expr")) continue;
            const plus = tree.formHeader(kv.value);
            try testing.expectEqualStrings("+", plus.head);
            try testing.expect(plus.namespace == null);
            try testing.expectEqual(@as(usize, 2), plus.children.len);
            try testing.expectEqual(Ast.Tag.number_i64, tree.tagOf(plus.children[0]));

            const since = tree.formHeader(plus.children[1]);
            try testing.expectEqualStrings("since", since.head);
            try testing.expect(since.namespace == null);
            try testing.expectEqual(@as(usize, 1), since.children.len);

            const rel = tree.formHeader(since.children[0]);
            try testing.expectEqualStrings("start", rel.head);
            try testing.expect(rel.namespace == null);
            try testing.expectEqualStrings("close", tree.symbolText(rel.children[0]));
            try testing.expectEqualStrings(
                "(start close)",
                source[tree.spanOf(since.children[0]).start..tree.spanOf(since.children[0]).end],
            );
            found = true;
        }
    }
    try testing.expect(found);
}

test "fromSjon: a namespace-qualified origin reads like a bare one" {
    // The lowering scans the expression's text, so the loader and the
    // scanner must agree on what a qualified head is. SJON's tree splits
    // `tempura/since` into namespace `tempura` and head `since`; this
    // pins that both forms name the same origin and land the same.
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name close :at 16b :dur 8b)
        \\(lane :name a :kind formula :target a :expr (tempura/since (tempura/start close)))
        \\(lane :name b :kind formula :target b :expr (since (start close)))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();
    try expectSilence(&res);
    try testing.expectEqual(@as(usize, 1), res.doc.lanes[0].origins.len);
    try testing.expectEqual(@as(usize, 1), res.doc.lanes[1].origins.len);
    try testing.expectEqual(try beatTick(16), res.doc.lanes[0].origins[0].from_tick);
    try testing.expectEqualStrings(
        "(tempura/since (tempura/start close))",
        source[res.doc.lanes[0].origins[0].span.start..res.doc.lanes[0].origins[0].span.end],
    );
    // The exporter has only the expression, so each origin's span less the
    // expression's start is where its form sits inside that text — pinned
    // here, at the two numbers' source. The qualified lane's form is its
    // own text, as written.
    const forms = [_][]const u8{
        "(tempura/since (tempura/start close))",
        "(since (start close))",
    };
    for (res.doc.lanes, forms) |lane, form| {
        try testing.expect(!lane.origins_dropped);
        const expr = lane.expr_src.?;
        const origin = lane.origins[0];
        const from = origin.span.start - lane.expr_span.start;
        const to = origin.span.end - lane.expr_span.start;
        try testing.expectEqualStrings(form, expr[from..to]);
    }
}

test "fromSjon: a keyframe value or a :range f32 cannot hold is the manifest's refusal and a 0" {
    // `@floatCast` answered an infinity for `1e39`, and SJON reads `1e999`
    // as one already: the manifest's `:repr f32` said `sjon_diagnostic`,
    // and the Doc carried the infinity on into the exporters and the
    // score of any host that builds a document that loaded with errors.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const cases = [_]struct { value: []const u8, want: [2]f32 }{
        .{ .value = "1e999", .want = .{ 0, 0 } },
        .{ .value = "-1e999", .want = .{ 0, 0 } },
        .{ .value = "1e39", .want = .{ 0, 0 } },
        .{ .value = "[0.5 1e39]", .want = .{ 0.5, 0 } },
        .{ .value = "[1e999 0.25]", .want = .{ 0, 0.25 } },
    };
    for (cases) |c| {
        const source = try std.fmt.allocPrintSentinel(gpa, "{s}" ++
            "(lane :name glow :kind curve\n  (keyframe :at 0q :value {s}))\n", .{
            preamble,
            c.value,
        }, 0);
        defer gpa.free(source);
        var res = try fromSource(gpa, &schema, source, null);
        defer res.deinit();
        try testing.expect(res.diags.count(.sjon_diagnostic) >= 1);
        const k = res.doc.lanes[0].keyframes[0];
        try testing.expectEqual(c.want[0], k.value[0]);
        try testing.expectEqual(c.want[1], k.value[1]);
    }

    var ranged = try fromSource(gpa, &schema, preamble ++
        \\(lane :name glow :kind curve :range [0 1e39]
        \\  (keyframe :at 0q :value 0.5))
        \\
    , null);
    defer ranged.deinit();
    try testing.expect(ranged.diags.count(.sjon_diagnostic) >= 1);
    try testing.expectEqual([2]f32{ 0, 0 }, ranged.doc.lanes[0].range.?);
}

test "fromSjon: Doc.tempo_bounds are the manifest's own qpm-value and us-per-quarter" {
    // The edit engine plans a tempo point with no schema in hand, so it
    // asks `Doc.tempoInManifest`; this reads the preloaded manifest's
    // `(numeric-bounds …)` so the restated numbers cannot drift from it.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    const tempura = schema.preloaded.plugins[0];
    try testing.expectEqualStrings("tempura", tempura.name);

    const b = Doc.tempo_bounds;
    try expectBounds(tempura, "qpm-value", b.qpm_min, b.qpm_max);
    try expectBounds(tempura, "us-per-quarter", @floatFromInt(b.us_min), @floatFromInt(b.us_max));

    // …and the predicate reads them inclusively, both spellings.
    const at = struct {
        fn qpm(q: f64) Doc.TempoPoint {
            return .{ .tick = 0, .tempo = .{ .qpm = q } };
        }
        fn us(u: u32) Doc.TempoPoint {
            return .{ .tick = 0, .tempo = .{ .us = u } };
        }
    };
    try testing.expect(Doc.tempoInManifest(at.qpm(1)));
    try testing.expect(Doc.tempoInManifest(at.qpm(1000)));
    try testing.expect(!Doc.tempoInManifest(at.qpm(1000.5)));
    try testing.expect(!Doc.tempoInManifest(at.qpm(0.5)));
    try testing.expect(!Doc.tempoInManifest(at.qpm(std.math.nan(f64))));
    try testing.expect(Doc.tempoInManifest(at.us(16_777_215)));
    try testing.expect(!Doc.tempoInManifest(at.us(16_777_216)));
    try testing.expect(!Doc.tempoInManifest(at.us(0)));
}

/// `kind` of `plugin` is a number bounded to exactly `[lo, hi]`, both
/// ends inclusive.
fn expectBounds(plugin: sjon.Plugin.Plugin, kind: []const u8, lo: f64, hi: f64) !void {
    for (plugin.value_kinds) |k| {
        if (!std.mem.eql(u8, k.name, kind)) continue;
        const n = k.numeric orelse return error.KindHasNoBounds;
        try testing.expectEqual(lo, n.min.?.value);
        try testing.expectEqual(hi, n.max.?.value);
        try testing.expect(!n.exclusive_min and !n.exclusive_max);
        return;
    }
    return error.KindNotInManifest;
}

test "fromSjon: a pass-through root is kept verbatim, with the comments above it" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var res = try fromSource(gpa, &schema, preamble ++
        \\; pacer's form, pass-through
        \\(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)
        \\(target :name glow :arity 1)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(usize, 2), res.doc.passthrough.len);
    try testing.expectEqualStrings("control", res.doc.passthrough[0].head);
    try testing.expectEqualStrings(
        "(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)",
        res.doc.passthrough[0].text,
    );
    try testing.expectEqual(@as(usize, 1), res.doc.passthrough[0].comments.len);
    try testing.expectEqualStrings(
        "; pacer's form, pass-through",
        res.doc.passthrough[0].comments[0],
    );
}

test "fromSjon.parseNoteName: the midi set's convention, middle C is C4" {
    try testing.expectEqual(@as(u7, 60), parseNoteName("C4").?);
    try testing.expectEqual(@as(u7, 61), parseNoteName("C#4").?);
    try testing.expectEqual(@as(u7, 61), parseNoteName("Db4").?);
    try testing.expectEqual(@as(u7, 0), parseNoteName("C-1").?);
    try testing.expectEqual(@as(u7, 127), parseNoteName("G9").?);
    try testing.expectEqual(@as(u7, 69), parseNoteName("A4").?);
    try testing.expectEqual(@as(u7, 62), parseNoteName("C##4").?);

    try testing.expect(parseNoteName("H9") == null);
    try testing.expect(parseNoteName("C") == null);
    try testing.expect(parseNoteName("") == null);
    try testing.expect(parseNoteName("C#") == null);
    try testing.expect(parseNoteName("G10") == null); // past 127
    try testing.expect(parseNoteName("C-2") == null); // below 0
}

test "fromSjon.parseNoteName: an octave past any key is null, never an overflow" {
    // `(octave + 1) * 12` was i32 arithmetic on an unbounded `parseInt`:
    // `"C300000000"` overflowed it on text any document can carry.
    try testing.expect(parseNoteName("C300000000") == null);
    try testing.expect(parseNoteName("C2147483647") == null);
    try testing.expect(parseNoteName("B#-2147483648") == null);
    try testing.expect(parseNoteName("C99999999999999999999") == null);
    // An enharmonic spelling outside octaves -1..9 still reads: B#-2 is
    // C-1, and the bounds are the ones every key can be spelled inside.
    try testing.expectEqual(@as(u7, 0), parseNoteName("B#-2").?);
    try testing.expectEqual(@as(u7, 0), parseNoteName("C############-2").?);
    try testing.expectEqual(@as(u7, 127), parseNoteName("Gbbbbbbbbbbbb10").?);
    // More than an octave of accidentals is not a spelling of a key.
    try testing.expect(parseNoteName("C#############4") == null);
    try expectCode(preamble ++
        \\(lane :name flash :kind notes
        \\  (note :at 0q :dur 1q :key "C300000000"))
    , .note_key_invalid);
}

test "fromSjon: the slot-local defaults restated here are the manifest's" {
    // `note`, `keyframe` and `clip` are declared LOCAL to `(lane …)`, and
    // SJON's materialized-defaults overlay is keyed by a global form
    // lookup, so the four constants at the top of this file are the only
    // copy of those defaults in the repo. This is what keeps them from
    // drifting: the manifest is read back and compared.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const tempura = schema.preloaded.plugins[0];
    var lane: ?sjon.Plugin.FormSpec = null;
    for (tempura.forms) |f| {
        if (std.mem.eql(u8, f.name, "lane")) lane = f;
    }
    const locals = lane.?.local_forms;

    var seen: usize = 0;
    for (locals) |form| {
        for (form.keys) |key| {
            const d = key.default orelse continue;
            if (std.mem.eql(u8, form.name, "note") and std.mem.eql(u8, key.name, "vel")) {
                try testing.expectEqual(@as(f64, default_vel), d.number);
                seen += 1;
            } else if (std.mem.eql(u8, form.name, "keyframe") and
                std.mem.eql(u8, key.name, "ease"))
            {
                try testing.expectEqualStrings(default_ease, d.symbol);
                seen += 1;
            } else if (std.mem.eql(u8, form.name, "clip") and std.mem.eql(u8, key.name, "repeat")) {
                try testing.expectEqual(@as(f64, default_repeat), d.number);
                seen += 1;
            } else if (std.mem.eql(u8, form.name, "clip") and
                std.mem.eql(u8, key.name, "transpose"))
            {
                try testing.expectEqual(@as(f64, default_transpose), d.number);
                seen += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 4), seen);
}

// ---------------------------------------------------------------------
// The anchored half: the tiers, the conductors, the anchor's bytes
// ---------------------------------------------------------------------

/// Load `source` with a resolver and hand the whole result back. The
/// anchored tests read the map and the tiers, not just the report.
fn load(gpa: Allocator, source: [:0]const u8, resolver: ?Resolver.Resolver) !Result {
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    return fromSource(gpa, &schema, source, resolver);
}

/// A document conducted by an inline SMF dump whose tempo sits on the
/// SECOND track and whose meter is `[3 4]` — so a `bar` position is
/// three quarters and not four.
const conducted_smf =
    \\(timeline :conductor song)
    \\(anchor :id song :kind smf :file "x.mid")
    \\(midi/smf :format 1 :division 480)
    \\(midi/mtrk
    \\  (time-signature :at 0 :num 3 :denom 4 :clocks 24 :thirty-seconds 8)
    \\  (end-of-track :at 1920))
    \\(midi/mtrk
    \\  (set-tempo :at 0 :us 500000)
    \\  (set-tempo :at 960 :us 400000)
    \\  (end-of-track :at 1920))
    \\(cue :name "two" :at 1bar)
;

test "fromSjon: an inline (midi/smf …) reads into the tier its anchor names" {
    const gpa = testing.allocator;
    var res = try load(gpa, conducted_smf, null);
    defer res.deinit();

    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    try testing.expectEqual(@as(usize, 0), res.diags.items().len);

    try testing.expectEqual(@as(usize, 1), res.doc.midi.len);
    try testing.expectEqualStrings("song", res.doc.midi[0].anchor);
    // The header root and BOTH `(midi/mtrk …)` roots are one dump.
    try testing.expectEqual(@as(usize, 2), res.doc.midi[0].sequence.tracks.len);
    try testing.expect(res.doc.anchorById("song").?.inline_dump);
}

test "fromSjon: an SMF conductor's tempo is honoured on any track, and its meter rules bars" {
    const gpa = testing.allocator;
    var res = try load(gpa, conducted_smf, null);
    defer res.deinit();

    // Two segments, the second from the track that carries no meter:
    // "tempo on any track is honoured" (plan 03, rule 2).
    try testing.expectEqual(@as(usize, 2), res.map.segments.len);
    try testing.expectEqual(@as(i64, 0), res.map.segments[0].tick);
    try testing.expectEqual(@as(f64, 500_000), res.map.segments[0].us);
    // 960 SMF ticks at 480 PPQ is two quarter notes.
    try testing.expectEqual(@as(i64, 2 * Grid.TPQ), res.map.segments[1].tick);
    try testing.expectEqual(@as(f64, 400_000), res.map.segments[1].us);
    // …and the file's `[3 4]` is what `1bar` means in the document.
    try testing.expectEqual(@as(i64, 3 * Grid.TPQ), res.doc.cues[0].at);
}

/// `conducted_smf`'s inline tier as a FILE, plus a document that only
/// names it: the same conductor said by reference. The bytes come out of
/// the canonical writer rather than a literal so the two spellings
/// cannot drift apart, and the anchor's `:size` / `:sha256` are that
/// file's own — a by-reference anchor that declares neither is
/// `anchor_mismatch` the moment a resolver reads it.
const ByReference = struct {
    inline_res: Result,
    written: smf.Written,
    source: [:0]u8,
    entries: [1]Resolver.Memory.Entry,

    fn init(gpa: Allocator) !ByReference {
        var inline_res = try load(gpa, conducted_smf, null);
        errdefer inline_res.deinit();
        var written = try smf.write(gpa, &inline_res.doc.midi[0].sequence, .{});
        errdefer written.deinit();

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(written.bytes, &digest, .{});
        var hex: [64]u8 = undefined;
        for (digest, 0..) |b, i| {
            _ = try std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{b});
        }

        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind smf :file "x.mid" :size {d} :sha256 "{s}")
            \\(cue :name "two" :at 1bar)
            \\
        , .{ written.bytes.len, hex }, 0);
        errdefer gpa.free(source);

        return .{
            .inline_res = inline_res,
            .written = written,
            .source = source,
            .entries = .{.{ .path = "x.mid", .bytes = written.bytes }},
        };
    }

    /// A resolver over the one file. Borrows `self`, so the caller keeps
    /// it alive for the load.
    fn table(self: *const ByReference) Resolver.Memory {
        return .{ .entries = &self.entries };
    }

    fn deinit(self: *ByReference, gpa: Allocator) void {
        gpa.free(self.source);
        self.written.deinit();
        self.inline_res.deinit();
    }
};

test "fromSjon: a by-reference conductor is timed by the file the resolver read" {
    // The final review's C1: the resolver had already read and VERIFIED
    // these bytes, and the document was timed by the placeholder anyway
    // — `validate` said nothing, `timeline` said 500 000 microseconds
    // and `export-score` said `:bpm 120`. Plan 03's rules 2 and 3 make
    // no inline/by-reference distinction, so the two spellings of one
    // conductor give one map, segment for segment and bar for bar.
    const gpa = testing.allocator;
    var fx = try ByReference.init(gpa);
    defer fx.deinit(gpa);

    const t = fx.table();
    var res = try load(gpa, fx.source, Resolver.memory(&t));
    defer res.deinit();

    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expect(res.doc.anchors[0].resolved);
    try testing.expect(!res.doc.anchors[0].inline_dump);
    // The bytes travel with the document, which is what lets the layers
    // above build the same tables with no resolver of their own.
    try testing.expect(res.doc.conductor_bytes != null);
    try testing.expect(!conductedPlaceholder(&res.doc));

    // The FILE's two segments, not the placeholder's one.
    try testing.expectEqual(@as(usize, 2), res.map.segments.len);
    try testing.expectEqual(@as(f64, 500_000), res.map.segments[0].us);
    try testing.expectEqual(@as(i64, 2 * Grid.TPQ), res.map.segments[1].tick);
    try testing.expectEqual(@as(f64, 400_000), res.map.segments[1].us);
    // …and the file's `[3 4]`, which is what makes `1bar` three quarters.
    try testing.expectEqual(@as(i64, 3 * Grid.TPQ), res.doc.cues[0].at);

    // The inline twin, echoed against it: one text or a bug.
    var from_inline: std.Io.Writer.Allocating = .init(gpa);
    defer from_inline.deinit();
    var from_ref: std.Io.Writer.Allocating = .init(gpa);
    defer from_ref.deinit();
    try fx.inline_res.map.echo(&from_inline.writer);
    try res.map.echo(&from_ref.writer);
    try testing.expectEqualStrings(from_inline.written(), from_ref.written());

    // `mapOf` over the finished value takes the same arm — the one
    // owner is `conductorOf` and nothing else chooses.
    var again = try mapOf(gpa, &res.doc);
    defer again.deinit();
    var from_mapof: std.Io.Writer.Allocating = .init(gpa);
    defer from_mapof.deinit();
    try again.echo(&from_mapof.writer);
    try testing.expectEqualStrings(from_ref.written(), from_mapof.written());
}

test "fromSjon: a by-reference conductor nobody can read is anchor_unavailable, not a silence" {
    // The other half of C1's fix: with no resolver (wasm without
    // `tpr_attachAnchor`, a host with no filesystem) the placeholder
    // STAYS — plan 03 needs a document to be answerable — but a
    // conducted document is told, as an ERROR, that the answers are the
    // placeholder's. Plan 02's "recorded unresolved and silent" holds for
    // an anchor that merely carries content; it cannot hold for the one
    // that keeps time.
    const gpa = testing.allocator;
    var fx = try ByReference.init(gpa);
    defer fx.deinit(gpa);

    var res = try load(gpa, fx.source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_unavailable));
    try testing.expect(res.diags.hasErrors());
    try testing.expect(res.doc.conductor_bytes == null);
    try testing.expect(conductedPlaceholder(&res.doc));
    // One segment at the placeholder's 500 000 microseconds, and `1bar`
    // is four quarters again because the file's `[3 4]` is not here.
    try testing.expectEqual(@as(usize, 1), res.map.segments.len);
    try testing.expectEqual(@as(f64, 500_000), res.map.segments[0].us);
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), res.doc.cues[0].at);
}

test "fromSjon: a conductor's file that verifies but is not that kind is anchor_unavailable" {
    // The re-review's Minor 1. `:size` and `:sha256` answer "is this the
    // file the document was written against"; they cannot answer "is
    // this a `.mid`". Both readers are TOTAL, so a verified blob of
    // nothing came back as an empty `Sequence` and conducted the
    // document at the placeholder in silence — `validate` clean,
    // `export-score` at `:bpm 120`.
    const gpa = testing.allocator;

    const junk = "not a midi file at all";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(junk, &digest, .{});
    var hex: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        _ = try std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{b});
    }
    const source = try std.fmt.allocPrintSentinel(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind smf :file "x.mid" :size {d} :sha256 "{s}")
        \\(cue :name "two" :at 1bar)
        \\
    , .{ junk.len, hex }, 0);
    defer gpa.free(source);

    const entries = [_]Resolver.Memory.Entry{.{ .path = "x.mid", .bytes = junk }};
    const table: Resolver.Memory = .{ .entries = &entries };
    var res = try load(gpa, source, Resolver.memory(&table));
    defer res.deinit();

    // The anchor VERIFIED — that is the whole point of the case — and
    // the conductor still refused it, naming the kind.
    try testing.expect(res.doc.anchors[0].resolved);
    try testing.expectEqual(@as(usize, 0), res.diags.count(.anchor_mismatch));
    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_unavailable));
    const d = res.findDiag(.anchor_unavailable).?;
    try testing.expect(std.mem.indexOf(u8, d.message, "not a readable smf") != null);

    // …and the bytes are NOT kept on the document, so the two layers
    // above and `export-score` all see the placeholder for what it is.
    try testing.expect(res.doc.conductor_bytes == null);
    try testing.expect(conductedPlaceholder(&res.doc));
    try testing.expectEqual(@as(usize, 1), res.map.segments.len);
    try testing.expectEqual(@as(f64, 500_000), res.map.segments[0].us);
}

test "fromSjon: an anchor :size no u64 can hold saturates and says anchor_mismatch" {
    // `:size 1e30` used to panic in `readAnchors` on an
    // `@intFromFloat` — a defect of the CAST, over user input the root
    // contract says is never asserted on. Saturated, it disagrees with
    // the file the resolver read and is a diagnostic with a span.
    const gpa = testing.allocator;
    const table: Resolver.Memory = .{ .entries = &.{
        .{ .path = "x.it", .bytes = "IMPMbytes" },
    } };
    var res = try load(
        gpa,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(anchor :id song :kind it :file "x.it" :size 1e30 :sha256 "9f2a00000000000000000000000000000000000000000000000000000000abcd")
    ,
        Resolver.memory(&table),
    );
    defer res.deinit();

    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), res.doc.anchors[0].size.?);
    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
    try testing.expect(!res.doc.anchors[0].resolved);
}

test "fromSjon.mapOf: the map a Doc answers with is the map its load stored" {
    // One document, two ways to the same map: the walk builds one while
    // it resolves, and a consumer holding only the value asks for it
    // again. They agree segment for segment, bar for bar — including the
    // CONDUCTOR branch, where the tables are the file's and not the
    // document's, and including `:length`'s default, where the anchor's
    // own end is half the rule.
    const gpa = testing.allocator;
    for ([_][:0]const u8{
        conducted_smf,
        \\(timeline :title "native")
        \\(tempo-point :at 0q :qpm 125)
        \\(meter-point :at 0bar :sig [3 4])
        \\(lane :name flash (note :at 0q :dur 1q :key 36))
        ,
        \\(timeline :conductor song)
        \\(anchor :id song :kind smf :file "x.mid")
        \\(cue :name "one" :at 1bar)
        ,
    }) |source| {
        var res = try load(gpa, source, null);
        defer res.deinit();

        var again = try mapOf(gpa, &res.doc);
        defer again.deinit();

        try testing.expectEqual(res.map.length, again.length);
        try testing.expectEqual(res.map.end, again.end);
        try testing.expectEqual(res.map.integral, again.integral);
        try testing.expectEqual(res.map.segments.len, again.segments.len);
        for (res.map.segments, again.segments) |a, b| {
            try testing.expectEqual(a.tick, b.tick);
            try testing.expectEqual(a.us, b.us);
        }
        try testing.expectEqual(res.map.meters.len, again.meters.len);
        for (res.map.meters, again.meters) |a, b| {
            try testing.expectEqual(a.tick, b.tick);
            try testing.expectEqual(a.n, b.n);
            try testing.expectEqual(a.d, b.d);
        }
        try testing.expectEqualSlices(i64, res.map.bars, again.bars);
    }
}

test "fromSjon: a conducted document with no :length ends where its anchor's material does" {
    // Plan 02's `:length` default is "the end of the last event or clip,
    // rounded up to a bar", and for a CONDUCTED document the events are
    // the anchor's: `Conductor.end` is the other half of the rule, which
    // `contentEnd` alone cannot see because it walks the DOCUMENT's own
    // lanes. Both of this layer's answers — the map `fromSource` stores
    // and the one `mapOf` rebuilds from the value — carry it, and a
    // regression would show up here as a length of zero and a playhead
    // that cannot leave tick 0.
    const gpa = testing.allocator;

    // SMF: the last event is at 1920 pulses of 480, which is four
    // quarters — two bars of the file's own [3 4].
    var smf_res = try load(gpa, conducted_smf, null);
    defer smf_res.deinit();
    try testing.expect(smf_res.doc.length == null);
    try testing.expectEqual(@as(i64, 6 * Grid.TPQ), smf_res.map.length);
    var smf_again = try mapOf(gpa, &smf_res.doc);
    defer smf_again.deinit();
    try testing.expectEqual(smf_res.map.length, smf_again.length);

    // IT: 16 rows of speed 6 at 24 ticks to the quarter is four quarters,
    // one bar of the highlight's [4 4].
    var it_res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(it/module
        \\  (it/timing :speed 6 :tempo 125 :highlight [4 16])
        \\  (it/orders 0)
        \\  (it/pattern 0 :rows 16
        \\    (row 0 (ev 1 :note "C-5" :ins 1))))
    , null);
    defer it_res.deinit();
    try testing.expect(it_res.doc.length == null);
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), it_res.map.length);
    var it_again = try mapOf(gpa, &it_res.doc);
    defer it_again.deinit();
    try testing.expectEqual(it_res.map.length, it_again.length);
}

test "fromSjon: a file with no tempo or meter event conducts at 120 in [4 4]" {
    const gpa = testing.allocator;
    var res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind smf :file "x.mid")
        \\(midi/smf :format 1 :division 480)
        \\(midi/mtrk (end-of-track :at 1920))
        \\(cue :name "one" :at 1bar)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(usize, 1), res.map.segments.len);
    try testing.expectEqual(@as(f64, 500_000), res.map.segments[0].us);
    try testing.expectEqual(@as(i64, 4 * Grid.TPQ), res.doc.cues[0].at);
}

test "fromSjon.smfConductor: SMPTE is one 120-qpm segment and its tempo events are ignored" {
    const gpa = testing.allocator;

    // A SMPTE division never survives a DUMP — the printer writes the
    // converted PPQ (plan 05, "Chunks") — so the rule is reached with a
    // sequence read from bytes, which is what `tempura dump` has.
    var seq = seq: {
        var b: smf.Builder = .init(gpa);
        errdefer b.deinit();
        b.format = 0;
        b.division = .{ .smpte = .{ .fps = 25, .tpf = 40 } };
        const t = try b.addTrack();
        try b.addEvent(t, 0, .set_tempo, .{ .tempo = 400_000 });
        try b.addEvent(t, 500, .set_tempo, .{ .tempo = 300_000 });
        try b.addEvent(t, 1000, .end_of_track, .empty);
        break :seq try b.finish();
    };
    defer seq.deinit();

    var c = try smfConductor(gpa, &seq, .{ .start = 0, .end = 1 });
    defer c.deinit();

    try testing.expectEqual(@as(usize, 1), c.tempo.len);
    try testing.expectEqual(@as(i64, 0), c.tempo[0].tick);
    try testing.expectEqual(@as(u32, 500_000), c.tempo[0].tempo.us);
    // Both of them, named once — and 25 × 40 / 2 is 500, which does not
    // divide the grid, so the same dump says that too.
    try testing.expectEqual(@as(usize, 1), c.diags.count(.smpte_tempo_ignored));
    try testing.expectEqual(@as(usize, 1), c.diags.count(.division_inexact));
    for (c.diags.items()) |d| {
        if (d.code != .smpte_tempo_ignored) continue;
        try testing.expect(std.mem.indexOf(u8, d.message, "2 set-tempo") != null);
    }
}

test "fromSjon.smfConductor: an inexact division is named once, and format 2 conducts nothing" {
    const gpa = testing.allocator;

    var seq = seq: {
        var b: smf.Builder = .init(gpa);
        errdefer b.deinit();
        b.format = 2;
        // 500 does not divide TPQ (plan 03, "The grid").
        b.division = .{ .ppq = 500 };
        const t = try b.addTrack();
        try b.addEvent(t, 0, .set_tempo, .{ .tempo = 500_000 });
        try b.addEvent(t, 1, .set_tempo, .{ .tempo = 400_000 });
        try b.addEvent(t, 2, .set_tempo, .{ .tempo = 300_000 });
        try b.addEvent(t, 500, .end_of_track, .empty);
        break :seq try b.finish();
    };
    defer seq.deinit();

    var c = try smfConductor(gpa, &seq, .{ .start = 0, .end = 1 });
    defer c.deinit();

    // Once for the FILE, not once per event it rounded.
    try testing.expectEqual(@as(usize, 1), c.diags.count(.division_inexact));
    try testing.expectEqual(@as(usize, 1), c.diags.count(.smf_format2));
    try testing.expectEqual(@as(usize, 3), c.tempo.len);
}

test "fromSjon.smfConductor: events past the grid ceiling are tick_overflow, once for the file" {
    // At division 1 one SMF tick is TPQ grid ticks, so SMF tick 2^28 — one
    // maximal VLQ delta — is past `MAX_TICK = 2^53`. `smfToTicks`
    // saturated it and flagged `overflow`, and nothing read the flag: the
    // map took a tempo change and an end at the ceiling with no word.
    const gpa = testing.allocator;
    const far: i64 = 1 << 28;
    try testing.expect(Grid.smfToTicks(far, 1).overflow);

    var seq = seq: {
        var b: smf.Builder = .init(gpa);
        errdefer b.deinit();
        b.division = .{ .ppq = 1 };
        const t = try b.addTrack();
        try b.addEvent(t, 0, .set_tempo, .{ .tempo = 500_000 });
        try b.addEvent(t, far, .set_tempo, .{ .tempo = 400_000 });
        try b.addEvent(t, far + 1, .end_of_track, .empty);
        break :seq try b.finish();
    };
    defer seq.deinit();

    var c = try smfConductor(gpa, &seq, .{ .start = 3, .end = 9 });
    defer c.deinit();
    try testing.expectEqual(@as(usize, 1), c.diags.count(.tick_overflow));
    const d = c.diags.items()[0];
    try testing.expectEqual(Diag.Span{ .start = 3, .end = 9 }, d.span);
    try testing.expect(std.mem.indexOf(u8, d.message, "2 event(s)") != null);
    // Read AT the ceiling, which is what the diagnostic says.
    try testing.expectEqual(Grid.MAX_TICK, c.end);
    try testing.expectEqual(Grid.MAX_TICK, c.tempo[c.tempo.len - 1].tick);

    // …and a file inside the ceiling says nothing of it.
    var near = seq: {
        var b: smf.Builder = .init(gpa);
        errdefer b.deinit();
        b.division = .{ .ppq = 1 };
        const t = try b.addTrack();
        try b.addEvent(t, 0, .set_tempo, .{ .tempo = 500_000 });
        try b.addEvent(t, 1_000_000, .end_of_track, .empty);
        break :seq try b.finish();
    };
    defer near.deinit();
    var quiet = try smfConductor(gpa, &near, .{ .start = 0, .end = 1 });
    defer quiet.deinit();
    try testing.expectEqual(@as(usize, 0), quiet.diags.count(.tick_overflow));
}

test "fromSjon.smfConductor: equal ticks keep file order and the last one wins" {
    const gpa = testing.allocator;

    var seq = seq: {
        var b: smf.Builder = .init(gpa);
        errdefer b.deinit();
        b.division = .{ .ppq = 96 };
        const one = try b.addTrack();
        try b.addEvent(one, 0, .set_tempo, .{ .tempo = 500_000 });
        try b.addEvent(one, 96, .end_of_track, .empty);
        const two = try b.addTrack();
        try b.addEvent(two, 0, .set_tempo, .{ .tempo = 400_000 });
        try b.addEvent(two, 96, .end_of_track, .empty);
        break :seq try b.finish();
    };
    defer seq.deinit();

    var c = try smfConductor(gpa, &seq, .{ .start = 0, .end = 1 });
    defer c.deinit();

    try testing.expectEqual(@as(usize, 1), c.tempo.len);
    try testing.expectEqual(@as(u32, 400_000), c.tempo[0].tempo.us);
}

test "fromSjon: an inline (it/module …) conducts through the timing walk" {
    const gpa = testing.allocator;
    var res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(it/module
        \\  (it/timing :speed 6 :tempo 125 :highlight [4 16])
        \\  (it/orders 0 end)
        \\  (it/pattern 0 :rows 4 (row 2 (ev 1 :fx "T96"))))
        \\(cue :name "row two" :at 12t)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    try testing.expectEqual(@as(usize, 1), res.doc.it.len);

    // Two segments: the module's initial tempo, and the `T96` the walk
    // reads at row 2 — twelve IT ticks in, `Grid.IT_TICK` apiece.
    try testing.expectEqual(@as(usize, 2), res.map.segments.len);
    try testing.expectEqual(@as(i64, 0), res.map.segments[0].tick);
    try testing.expectEqual(@as(i64, 12 * Grid.IT_TICK), res.map.segments[1].tick);
    // `qpm` IS the IT tempo: 125 then 0x96 = 150.
    try testing.expectEqual(@as(f64, 60_000_000.0 / 125.0), res.map.segments[0].us);
    try testing.expectEqual(@as(f64, 60_000_000.0 / 150.0), res.map.segments[1].us);
    // …and the highlight [4 16] is four beats to a measure.
    try testing.expectEqual(@as(u8, 4), res.map.meters[0].n);
    try testing.expectEqual(@as(u8, 4), res.map.meters[0].d);
}

test "fromSjon.itConductor: the highlight is [major / minor 4], and [4 4] when there is none" {
    const gpa = testing.allocator;

    for ([_]struct { u8, u8, bool, u8 }{
        // minor, major, stated, expected numerator
        .{ 4, 16, true, 4 },
        .{ 3, 12, true, 4 },
        .{ 4, 12, true, 3 },
        .{ 6, 42, true, 7 },
        // Stated but meaningless, and not stated at all: `[4 4]`.
        .{ 0, 16, true, 4 },
        .{ 4, 16, false, 4 },
    }) |row| {
        var module = module: {
            var b: itf.Builder = .init(gpa);
            errdefer b.deinit();
            b.module.header.highlight_minor = row[0];
            b.module.header.highlight_major = row[1];
            if (row[2]) {
                b.module.header.special |= itf.model.special.highlight;
            } else b.module.header.special &= ~itf.model.special.highlight;
            _ = try b.addPattern(4);
            try b.addOrder(0);
            break :module b.finish();
        };
        defer module.deinit();

        var c = try itConductor(gpa, &module, .{ .start = 0, .end = 1 });
        defer c.deinit();
        try testing.expectEqual(@as(usize, 1), c.meter.len);
        try testing.expectEqual(row[3], c.meter[0].n);
        try testing.expectEqual(@as(u8, 4), c.meter[0].d);
    }
}

test "fromSjon: an anchor whose bytes do not match its :sha256 is anchor_mismatch" {
    const gpa = testing.allocator;

    const bytes = "MThd not really";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var right: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&right, "{x}", .{&digest});

    const store: Resolver.Memory = .{ .entries = &.{.{ .path = "x.mid", .bytes = bytes }} };

    // The truth first: the same bytes, the right size and the right
    // digest, and the anchor resolves in silence.
    {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline)
            \\(tempo-point :at 0q :qpm 120)
            \\(meter-point :at 0bar :sig [4 4])
            \\(anchor :id song :kind smf :file "x.mid" :size {d} :sha256 "{s}")
        , .{ bytes.len, right }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(@as(usize, 0), res.diags.items().len);
        try testing.expect(res.doc.anchorById("song").?.resolved);
    }

    // …and one wrong digit is a refusal, never a silent re-read.
    {
        var wrong = right;
        wrong[0] = if (wrong[0] == '0') '1' else '0';
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline)
            \\(tempo-point :at 0q :qpm 120)
            \\(meter-point :at 0bar :sig [4 4])
            \\(anchor :id song :kind smf :file "x.mid" :size {d} :sha256 "{s}")
        , .{ bytes.len, wrong }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
        try testing.expect(!res.doc.anchorById("song").?.resolved);
    }
}

test "fromSjon: a module's own (it/source …) that disagrees with the anchor is anchor_conflict" {
    try expectCode(
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "acid.it" :size 1284403)
        \\(it/module (it/source :file "other.it" :size 1284403))
    , .anchor_conflict);
    // …and one that agrees is simply accepted.
    try expectClean(
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "acid.it" :size 1284403)
        \\(it/module (it/source :file "acid.it" :size 1284403))
    );
}

test "fromSjon: a bound lane over an inline tier resolves its notes" {
    const gpa = testing.allocator;
    var res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(it/module
        \\  (it/orders 0 end)
        \\  (it/pattern 0 :rows 4
        \\    (row 0 (ev 3 "C-5" :ins 1 :vol 32))
        \\    (row 2 (ev 3 off))))
        \\(lane :name kick :kind notes :from song :channel 3 :target kick)
    , null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 0), res.diags.items().len);

    // The lane is BOUND: no content of its own, an address into the tier.
    const lane = res.doc.lanes[0];
    try testing.expectEqual(@as(usize, 0), lane.notes.len);
    try testing.expectEqual(@as(u6, 2), lane.binding.?.address.it.channel);

    // …and the tier answers it, through the walk that conducts it.
    var rowmap = try itf.walk.derive(gpa, &res.doc.it[0].module, .{});
    defer rowmap.deinit();
    const notes = try bridge_it.boundNotes(
        gpa,
        &res.doc.it[0].module,
        &rowmap,
        lane.binding.?.address.it.channel,
    );
    defer gpa.free(notes);

    try testing.expectEqual(@as(usize, 1), notes.len);
    try testing.expectEqual(@as(u7, 60), notes[0].key);
    // `round(32 · 127 / 64)` is 64, and the `off` two rows on ends it.
    try testing.expectEqual(@as(u7, 64), notes[0].vel);
    try testing.expectEqual(@as(i64, 0), notes[0].at);
    try testing.expectEqual(@as(i64, 12), notes[0].dur);
}

test "fromSjon: an inline module's (bin …) is checked against the anchor's verified bytes" {
    const gpa = testing.allocator;

    const bytes = "IMPM" ++ [_]u8{0} ** 60;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&digest});
    const store: Resolver.Memory = .{ .entries = &.{.{ .path = "x.it", .bytes = bytes }} };

    // 64 bytes of anchor: a region ending at 64 fits, one ending at 65
    // does not — and an offset is meaningful only against this exact
    // file (it 03, "The anchor").
    for ([_]struct { u32, usize }{ .{ 0x20, 0 }, .{ 0x21, 1 } }) |row| {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "x.it" :size {d} :sha256 "{s}")
            \\(it/module (it/instrument 1 :name "bass" :raw (bin :at 0x20 :len 0x{X})))
        , .{ bytes.len, hex, row[0] }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(row[1], res.diags.count(.it_parapointer_out_of_range));
    }
}

test "fromSjon: an inline dump's anchor is verified too, and says so when it cannot be" {
    const gpa = testing.allocator;

    const bytes = "IMPM" ++ [_]u8{0} ** 60;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    var hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&digest});
    const store: Resolver.Memory = .{ .entries = &.{.{ .path = "x.it", .bytes = bytes }} };

    const dump = "(it/module (it/instrument 1 :name \"bass\" :raw (bin :at 0x0 :len 0x10)))";

    // The truth first: an inline anchor that checks out resolves in
    // silence and its offsets are honoured.
    {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "x.it" :size {d} :sha256 "{s}")
            \\{s}
        , .{ bytes.len, hex, dump }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(@as(usize, 0), res.diags.items().len);
        try testing.expect(res.doc.anchorById("song").?.resolved);
        try testing.expectEqual(@as(u32, 0x10), res.doc.it[0].module.instruments[0].raw.len);
    }

    // A STALE digest: the file the offsets name has changed under the
    // document, and that is never a silent re-read (plan 02).
    {
        var wrong = hex;
        wrong[0] = if (wrong[0] == '0') '1' else '0';
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "x.it" :size {d} :sha256 "{s}")
            \\{s}
        , .{ bytes.len, wrong, dump }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        // Once, at the ANCHOR's span, and the offsets are dropped.
        try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
        try testing.expect(!res.doc.anchorById("song").?.resolved);
        const anchor_span = res.doc.anchorById("song").?.span;
        try testing.expectEqual(anchor_span.start, res.diags.items()[0].span.start);
    }

    // No digest at all is the same refusal: bytes honoured without one
    // cannot be verified (the controller's ruling on the two optional
    // keys), and an inline dump's `(bin …)` refs are bytes honoured.
    {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "x.it" :size {d})
            \\{s}
        , .{ bytes.len, dump }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
    }

    // …and a file the resolver cannot produce at all.
    {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "gone.it" :size {d} :sha256 "{s}")
            \\{s}
        , .{ bytes.len, hex, dump }, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, Resolver.memory(&store));
        defer res.deinit();
        try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_unavailable));
    }

    // With NO resolver nothing was asked of anybody, so nothing is said —
    // plan 02's own silence, unchanged.
    {
        const source = try std.fmt.allocPrintSentinel(gpa,
            \\(timeline :conductor song)
            \\(anchor :id song :kind it :file "x.it" :size 1 :sha256 "beef")
            \\{s}
        , .{dump}, 0);
        defer gpa.free(source);

        var res = try load(gpa, source, null);
        defer res.deinit();
        try testing.expectEqual(@as(usize, 0), res.diags.items().len);
    }
}

test "fromSjon: an inline (midi/smf …) anchor is verified on the same rule" {
    // An SMF dump honours no offset against its file, but plan 02 draws
    // no such line: `:size` and `:sha256` are verified "before any
    // (bin …) OR BOUND LANE is honoured", and a bound lane over a stale
    // dump is a lane over music the file no longer holds.
    const gpa = testing.allocator;
    const store: Resolver.Memory = .{ .entries = &.{.{ .path = "x.mid", .bytes = "MThd" }} };

    var res = try load(gpa,
        \\(timeline :conductor song)
        \\(anchor :id song :kind smf :file "x.mid" :size 4 :sha256 "beefbeef")
        \\(midi/smf :format 0 :division 96)
        \\(midi/mtrk (end-of-track :at 0))
    , Resolver.memory(&store));
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diags.count(.anchor_mismatch));
}

test "fromSjon: a bound IT curve lane names one :column" {
    // The mirror of the SMF surface check (plan 02, "(lane …)").
    try expectCode(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name bass-vol :kind curve :from song :channel 5)
    , .address_invalid);
    // With a column it is fine, and a bound NOTES lane never needed one.
    try expectClean(preamble ++
        \\(anchor :id song :kind it :file "x.it")
        \\(lane :name bass-vol :kind curve :from song :channel 5 :column vol)
        \\(lane :name kick :kind notes :from song :channel 3)
    );
}

// ---------------------------------------------------------------------
// Relations — a position written against a landmark
// ---------------------------------------------------------------------

/// The Tide conductor: 120 quarter notes a minute to `16b`, then 166, in
/// `[4 4]` — the tempo break every relation below is asked at. A beat is
/// a quarter here, so `Nb` is `Nq`.
const tide =
    \\(timeline)
    \\(tempo-point :at 0q :qpm 120)
    \\(tempo-point :at 16q :qpm 166)
    \\(meter-point :at 0bar :sig [4 4])
    \\
;

/// `n` beats as ticks on the fixture's `[4 4]`.
fn beatTick(n: f64) !i64 {
    return Pos.tickFromQuarters(n);
}

/// The section named `name`, failing the test when there is none.
fn sectionNamed(d: *const Doc.Doc, name: []const u8) !Doc.Section {
    for (d.sections) |s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    std.debug.print("\nno section named {s} among {d}\n", .{ name, d.sections.len });
    return error.TestUnexpectedResult;
}

/// A section opens `at` beats in and lasts `dur` beats.
fn expectWindow(d: *const Doc.Doc, name: []const u8, at: f64, dur: f64) !void {
    const s = try sectionNamed(d, name);
    errdefer std.debug.print("{s}: at {d}, dur {d}\n", .{ name, s.at, s.dur });
    try testing.expectEqual(try beatTick(at), s.at);
    try testing.expectEqual(try beatTick(dur), s.dur);
}

/// No diagnostic at all — an SJON one no more than a tempura one.
fn expectSilence(res: *const Result) !void {
    if (res.diags.items().len == 0) return;
    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    return error.UnexpectedDiagnostics;
}

/// The `n`th diagnostic of `code` says `message`, at a span whose text is
/// `token`.
fn expectDiag(
    res: *const Result,
    code: Diag.Code,
    n: usize,
    source: []const u8,
    token: []const u8,
    message: []const u8,
) !void {
    var seen: usize = 0;
    for (res.diags.items()) |d| {
        if (d.code != code) continue;
        if (seen == n) {
            errdefer std.debug.print("{t} #{d}: {s}\n", .{ code, n, d.message });
            try testing.expectEqualStrings(message, d.message);
            try testing.expectEqualStrings(token, source[d.span.start..d.span.end]);
            return;
        }
        seen += 1;
    }
    std.debug.print(
        "\nno {t} #{d} among {d} diagnostic(s):\n",
        .{ code, n, res.diags.items().len },
    );
    for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
    return error.TestUnexpectedResult;
}

test "fromSjon: a relation lands on its landmark, in dependency order, forward references included" {
    const gpa = testing.allocator;
    var res = try load(gpa, tide ++
        \\(section :name verse :at 0bar :dur 24b)
        \\(section :name close :at 16b :dur 8b)
        \\(section :name chorus :at 24b :until 52b)
        \\(cue :name "Drum accent" :id accent :at 24b)
        \\(section :name hit :at (at-cue accent 0.25b) :dur 1b)
        \\(section :name before :at (end close -1b) :dur 1b)
        \\(section :name late :at (end chorus -4b) :dur 1b)
        \\(section :name top :at (start chorus) :dur 1b)
        \\(section :name tail :at 40b :until (end chorus))
        \\(section :name c :at (start b) :dur 1b)
        \\(section :name b :at (end a) :dur 1b)
        \\(section :name a :at 60b :dur 2b)
    , null);
    defer res.deinit();
    try expectSilence(&res);
    const d = &res.doc;

    // Literals, a literal `:until`, and a `:until` that is a relation.
    try expectWindow(d, "verse", 0, 24);
    try expectWindow(d, "close", 16, 8);
    try expectWindow(d, "chorus", 24, 28);
    try expectWindow(d, "tail", 40, 12);

    // The brief's table: `(start chorus)` with chorus at 24b; `(end close
    // -1b)` with close 16b..24b; `(at-cue accent 0.25b)` with the cue at
    // 24b; `(end chorus -4b)` with chorus `:until 52b`. A `:dur` is
    // measured from the start it finds: `1b` from a quarter of the way
    // into a beat runs to the next beat line, as it always has.
    try expectWindow(d, "top", 24, 1);
    try expectWindow(d, "before", 23, 1);
    try expectWindow(d, "hit", 24.25, 0.75);
    try expectWindow(d, "late", 48, 1);

    // A forward chain: `c` opens where `b` closes and `b` where `a` does,
    // each naming a section declared AFTER it.
    try expectWindow(d, "a", 60, 2);
    try expectWindow(d, "b", 62, 1);
    try expectWindow(d, "c", 62, 1);

    // What was written is kept beside the ticks: the cue's `:id`, the
    // relation of each relation-written edge, the `:until` in either
    // spelling, and nothing on a literal.
    try testing.expectEqual(@as(usize, 11), d.sections.len);
    try testing.expectEqual(@as(usize, 1), d.cues.len);
    try testing.expectEqualStrings("accent", d.cues[0].id.?);
    try testing.expectEqual(try beatTick(24), d.cues[0].at);
    try testing.expect(d.cues[0].at_rel == null);

    const hit = try sectionNamed(d, "hit");
    try testing.expectEqual(Doc.Edge.at_cue, hit.at_rel.?.edge);
    try testing.expectEqualStrings("accent", hit.at_rel.?.target);
    try testing.expectEqual(@as(f64, 0.25), hit.at_rel.?.offset.?.value);
    try testing.expectEqual(Pos.Unit.b, hit.at_rel.?.offset.?.unit);

    const before = try sectionNamed(d, "before");
    try testing.expectEqual(Doc.Edge.end, before.at_rel.?.edge);
    try testing.expectEqual(@as(f64, -1), before.at_rel.?.offset.?.value);
    const top = try sectionNamed(d, "top");
    try testing.expect(top.at_rel.?.offset == null);
    const verse = try sectionNamed(d, "verse");
    try testing.expect(verse.at_rel == null and verse.until == null);

    const chorus = try sectionNamed(d, "chorus");
    try testing.expectEqual(@as(f64, 52), chorus.until.?.literal.value);
    try testing.expectEqual(Pos.Unit.b, chorus.until.?.literal.unit);
    const tail = try sectionNamed(d, "tail");
    try testing.expectEqual(Doc.Edge.end, tail.until.?.relation.edge);
    try testing.expectEqualStrings("chorus", tail.until.?.relation.target);
}

test "fromSjon: a beat is a beat on either side of a tempo break, and only its seconds show it" {
    const gpa = testing.allocator;
    var res = try load(gpa, tide ++
        \\(section :name edge :at 16b :dur 8b)
        \\(lane :name glow :kind curve
        \\  (keyframe :at (start edge -1b) :value 0.0)
        \\  (keyframe :at (start edge 1b) :value 0.1)
        \\  (keyframe :at (start edge 1.5q) :value 0.2)
        \\  (keyframe :at (start edge 7t) :value 0.3)
        \\  (keyframe :at (start edge 0.3b) :value 0.4))
    , null);
    defer res.deinit();
    try expectSilence(&res);
    const keys = res.doc.lanes[0].keyframes;
    try testing.expectEqual(@as(usize, 5), keys.len);

    // `edge` opens ON the break, at 16b: a beat back and a beat forward.
    const back = try beatTick(15);
    const fwd = try beatTick(17);
    try testing.expectEqual(back, keys[0].at);
    try testing.expectEqual(fwd, keys[1].at);
    try testing.expectApproxEqAbs(
        @as(f64, 0.5),
        res.map.secondsFromTick(try beatTick(16)) - res.map.secondsFromTick(back),
        1e-9,
    );
    try testing.expectApproxEqAbs(
        30.0 / 83.0,
        res.map.secondsFromTick(fwd) - res.map.secondsFromTick(try beatTick(16)),
        1e-9,
    );

    // `q` and `t` are the grid's own, and three tenths of a beat is exact:
    // one rounding, through `Pos.tickFromQuarters`.
    try testing.expectEqual(try beatTick(17.5), keys[2].at);
    try testing.expectEqual(try beatTick(16) + 7, keys[3].at);
    try testing.expectEqual(try beatTick(16) + 13_837_824, keys[4].at);

    // Every one of them keeps the relation that placed it, in its unit.
    try testing.expectEqual(Pos.Unit.b, keys[0].at_rel.?.offset.?.unit);
    try testing.expectEqual(Pos.Unit.q, keys[2].at_rel.?.offset.?.unit);
    try testing.expectEqual(Pos.Unit.t, keys[3].at_rel.?.offset.?.unit);
}

test "fromSjon: bar, s and f offsets, and a beat offset across a meter change, are offset_unsupported" {
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 2bar :sig [4 4])
        \\(section :name edge :at 2bar :dur 8b)
        \\(lane :name glow :kind curve
        \\  (keyframe :at (start edge 1bar) :value 0.0)
        \\  (keyframe :at (start edge 1s) :value 0.1)
        \\  (keyframe :at (start edge 1f) :value 0.2)
        \\  (keyframe :at (start edge -1b) :value 0.3)
        \\  (keyframe :at (start edge -1q) :value 0.4))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    // Each at its own offset token, and nothing said twice.
    try testing.expectEqual(@as(usize, 4), res.diags.count(.offset_unsupported));
    try testing.expectEqual(@as(usize, 4), res.diags.items().len);
    try expectDiag(&res, .offset_unsupported, 0, source, "1bar",
        "an offset in this unit is not supported yet; write it in q, t or b: (start edge 1bar)");
    try expectDiag(&res, .offset_unsupported, 1, source, "1s",
        "an offset in this unit is not supported yet; write it in q, t or b: (start edge 1s)");
    try expectDiag(&res, .offset_unsupported, 2, source, "1f",
        "an offset in this unit is not supported yet; write it in q, t or b: (start edge 1f)");
    // A beat OFFSET starts in the `[4 4]` the landmark sits in and may
    // not leave it; a quarter may.
    try expectDiag(&res, .offset_unsupported, 3, source, "-1b",
        "a beat offset may not cross a meter change: (start edge -1b)");

    // The refused keyframes are dropped like bad literals; the quarter
    // stays, one beat back from bar 2.
    try testing.expectEqual(@as(usize, 1), res.doc.lanes[0].keyframes.len);
    try testing.expectEqual(try beatTick(5), res.doc.lanes[0].keyframes[0].at);
}

test "fromSjon: a relation that lands off the grid is position_negative or tick_overflow, and drops its slot" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name wide :at 0b :dur 64b)
        \\(section :name x :at (start wide -1b) :dur 1b)
        \\(section :name y :at (start wide 1e15q) :dur 1b)
        \\(cue :name "n" :at (start wide -1b))
        \\(lane :name glow :kind curve
        \\  (keyframe :at (start wide -1b) :value 1.0))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 3), res.diags.count(.position_negative));
    try testing.expectEqual(@as(usize, 1), res.diags.count(.tick_overflow));
    try testing.expectEqual(@as(usize, 4), res.diags.items().len);
    try expectDiag(&res, .position_negative, 0, source, "(start wide -1b)",
        "(start wide -1b) lands before the start of the timeline");
    // The offset is spelled by the printer's number rule, as every
    // number in a message is.
    try expectDiag(&res, .tick_overflow, 0, source, "(start wide 1e15q)",
        "(start wide 1000000000000000q) lands past the grid ceiling 9007199254740992");

    // Like a bad literal: the section, the cue and the keyframe are gone,
    // and the landmark they named is untouched.
    try testing.expectEqual(@as(usize, 1), res.doc.sections.len);
    try testing.expectEqualStrings("wide", res.doc.sections[0].name);
    try testing.expectEqual(@as(usize, 0), res.doc.cues.len);
    try testing.expectEqual(@as(usize, 0), res.doc.lanes[0].keyframes.len);
}

test "fromSjon: a section that closes before it opens is bounds_reversed, and stays empty" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name zero :at 0b :dur 0b)
        \\(section :name lit :at 4b :until 1b)
        \\(section :name rel :at 4b :until (start zero))
        \\(section :name dep :at (end lit) :dur 1b)
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.diags.count(.bounds_reversed));
    try testing.expectEqual(@as(usize, 1), res.diags.count(.reference_unresolved));
    try testing.expectEqual(@as(usize, 3), res.diags.items().len);
    // Said at the END's token: the `:until` literal, then the relation.
    const opens = try beatTick(4);
    var text: [160]u8 = undefined;
    try expectDiag(&res, .bounds_reversed, 0, source, "1b", try std.fmt.bufPrint(
        &text,
        "section lit closes at tick {d}, before it opens at tick {d}",
        .{ try beatTick(1), opens },
    ));
    try expectDiag(&res, .bounds_reversed, 1, source, "(start zero)", try std.fmt.bufPrint(
        &text,
        "section rel closes at tick {d}, before it opens at tick {d}",
        .{ 0, opens },
    ));

    // Kept, empty — the name stays what its author wrote — and refused as
    // a landmark: the section that opened on `lit`'s end is dropped.
    const lit = try sectionNamed(&res.doc, "lit");
    try testing.expectEqual(opens, lit.at);
    try testing.expectEqual(@as(i64, 0), lit.dur);
    try testing.expectEqual(@as(f64, 1), lit.until.?.literal.value);
    const rel = try sectionNamed(&res.doc, "rel");
    try testing.expectEqual(opens, rel.at);
    try testing.expectEqual(@as(i64, 0), rel.dur);
    try testing.expectEqualStrings("zero", rel.until.?.relation.target);
    try testing.expectEqual(@as(usize, 3), res.doc.sections.len);
    try expectDiag(&res, .reference_unresolved, 0, source, "(end lit)",
        "this relation names lit.end, which does not resolve");
}

test "fromSjon: two cues that wait on each other are reference_cycle, once each, naming the whole path" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(cue :name "a" :id a :at (at-cue b))
        \\(cue :name "b" :id b :at (at-cue a))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.diags.count(.reference_cycle));
    try testing.expectEqual(@as(usize, 2), res.diags.items().len);
    try expectDiag(&res, .reference_cycle, 0, source, "(at-cue b)",
        "relations wait on each other in a circle: cue a → cue b → cue a");
    try expectDiag(&res, .reference_cycle, 1, source, "(at-cue a)",
        "relations wait on each other in a circle: cue b → cue a → cue b");
    try testing.expectEqual(@as(usize, 0), res.doc.cues.len);
}

test "fromSjon: x :until (start y) with y :at (end x) is a cycle, and a keyframe on it is reference_unresolved" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name x :at 0b :until (start y))
        \\(section :name y :at (end x) :dur 1b)
        \\(lane :name glow :kind curve
        \\  (keyframe :at (end x) :value 1.0))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.diags.count(.reference_cycle));
    try expectDiag(&res, .reference_cycle, 0, source, "(start y)",
        "relations wait on each other in a circle: x.end → y.start → x.end");
    try expectDiag(&res, .reference_cycle, 1, source, "(end x)",
        "relations wait on each other in a circle: y.start → x.end → y.start");

    // What merely HANGS OFF the cycle is not on it: one
    // `reference_unresolved`, naming the landmark it waited on.
    try testing.expectEqual(@as(usize, 1), res.diags.count(.reference_unresolved));
    try testing.expectEqual(@as(usize, 3), res.diags.items().len);
    try expectDiag(&res, .reference_unresolved, 0, source, "(end x)",
        "this relation names x.end, which does not resolve");
    try testing.expectEqual(@as(usize, 0), res.doc.sections.len);
    try testing.expectEqual(@as(usize, 0), res.doc.lanes[0].keyframes.len);
}

test "fromSjon: a relation's arity is relation_invalid, and so is a relation at the root or in a phrase's lane" {
    const gpa = testing.allocator;
    const wide = tide ++ "(section :name wide :at 0b :dur 64b)";
    const bad = [_][]const u8{
        "(section :name s :at (start) :dur 1b)",
        "(section :name s :at (start wide 1b 2b) :dur 1b)",
        "(section :name s :at (start wide wide) :dur 1b)",
        "(section :name s :at (start 1b wide) :dur 1b)",
        "(section :name s :at (start wide :offset 1b) :dur 1b)",
        "(section :name s :at 1b :until (end))",
        "(section :name s :at (since wide) :dur 1b)",
        "(cue :name \"c\" :at (at-cue wide 1b 2b))",
        "(lane :name glow :kind curve (keyframe :at (end) :value 1.0))",
        "(lane :name glow :kind curve (note :at (start) :dur 1q :key 60))",
        "(lane :name glow :kind notes (clip :at (at-cue wide 1b 2b) :phrase fill))",
    };
    // One landmark, then at most one offset; a relation's head is one of
    // the three. Each malformed relation is said once and drops its slot.
    for (bad) |form| {
        const source = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ wide, form }, 0);
        defer gpa.free(source);
        var res = try load(gpa, source, null);
        defer res.deinit();
        errdefer std.debug.print("{s}\n", .{form});
        try testing.expectEqual(@as(usize, 1), res.diags.count(.relation_invalid));
        try testing.expectEqual(@as(usize, 1), res.doc.sections.len);
    }

    // A relation is a VALUE: as a document root it is refused, and is not
    // passed through as a pacer root would be.
    for ([_][]const u8{ "(start wide)", "(end wide -1b)", "(at-cue wide)" }) |root| {
        const source = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ wide, root }, 0);
        defer gpa.free(source);
        var res = try load(gpa, source, null);
        defer res.deinit();
        try testing.expectEqual(@as(usize, 1), res.diags.count(.relation_invalid));
        try testing.expectEqual(@as(usize, 0), res.doc.passthrough.len);
    }

    // A phrase starts at its own tick 0 and is placed by a clip: a
    // relation inside one of its lanes has nothing to land on.
    var res = try load(gpa, wide ++
        \\(phrase :name fill :length 4b
        \\  (lane :name inner :kind curve
        \\    (keyframe :at (start wide) :value 1.0)))
    , null);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 1), res.diags.count(.relation_invalid));
    try testing.expectEqual(@as(usize, 1), res.diags.items().len);
    try testing.expectEqual(@as(usize, 0), res.doc.phrases[0].lanes[0].keyframes.len);
}

test "fromSjon: a section whose :name is no symbol is the manifest's complaint, and no landmark" {
    // The walk is total on a document the manifest has already refused: a
    // name that does not read is no crash and no landmark, the section is
    // what it always was, and a relation that cannot name it is SJON's.
    const gpa = testing.allocator;
    const source: [:0]const u8 = preamble ++
        \\(section :name "intro" :at 0bar :dur 16bar)
        \\(section :name next :at (start intro) :dur 1bar)
        \\(cue :name "a" :id a :at 1bar)
        \\(cue :name "b" :id a :at 2bar)
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();
    // The manifest's `wrong_underlying` for the name, SJON's own
    // `not_cross_ref` for the relation that cannot name it, and its
    // `duplicate_cross_ref_target` for the second `:id`: three of SJON's
    // and not a word from tempura.
    try testing.expectEqual(@as(usize, 3), res.diags.items().len);
    try testing.expectEqual(@as(usize, 3), res.diags.count(.sjon_diagnostic));
    try testing.expectEqual(@as(usize, 0), res.diags.count(.reference_unresolved));
    try testing.expectEqual(@as(usize, 0), res.diags.count(.relation_invalid));
    // The nameless section is kept as it always was, and the one that
    // named it is dropped like a bad literal; of two cues under one `:id`
    // both are kept, the first being the landmark.
    try testing.expectEqual(@as(usize, 1), res.doc.sections.len);
    try testing.expectEqualStrings("", res.doc.sections[0].name);
    try testing.expectEqual(@as(usize, 2), res.doc.cues.len);
    try testing.expectEqualStrings("a", res.doc.cues[0].id.?);
}

test "fromSjon: zero-length, overlapping and gapped sections are legal, and landmarks all the same" {
    const gpa = testing.allocator;
    var res = try load(gpa, tide ++
        \\(section :name one :at 0b :until 0b)
        \\(section :name zero :at 8b :dur 0b)
        \\(section :name two :at 2b :dur 8b)
        \\(section :name three :at 4b :dur 2b)
        \\(section :name far :at 40b :dur 1b)
        \\(section :name on-zero :at (start zero) :dur 1b)
        \\(section :name inside :at (end two) :dur 0b)
    , null);
    defer res.deinit();
    try expectSilence(&res);
    try expectWindow(&res.doc, "one", 0, 0);
    try expectWindow(&res.doc, "zero", 8, 0);
    try expectWindow(&res.doc, "two", 2, 8);
    try expectWindow(&res.doc, "three", 4, 2);
    try expectWindow(&res.doc, "far", 40, 1);
    try expectWindow(&res.doc, "on-zero", 8, 1);
    try expectWindow(&res.doc, "inside", 10, 0);
}

test "fromSjon: origins land on their landmarks, in expression order, forms kept" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name verse :at 0b :dur 16b)
        \\(section :name close :at 16b :dur 8b)
        \\(section :name chorus :at 24b :until 52b)
        \\(cue :name "First call" :id call :at 8b)
        \\(cue :name "Drum accent" :id accent :at 24b)
        \\(lane :name call-time :kind formula :target callAge :expr (since (at-cue call)))
        \\(lane :name hit-time :kind formula :target hitAge
        \\  :expr (since (at-cue accent 0.25b)))
        \\(lane :name before :kind formula :target before :expr (since (end close -1b)))
        \\(lane :name push :kind formula :target push
        \\  :expr (progress (start close) (end close) :outside clamp))
        \\(lane :name water :kind formula :target water
        \\  :expr (progress (start chorus) (end chorus -4b) :outside extend))
        \\(lane :name sea-time :kind formula :target seaBeat
        \\  :expr (+ 17 (since (start chorus))))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();
    try expectSilence(&res);
    const d = &res.doc;

    try testing.expectEqual(@as(usize, 6), d.lanes.len);
    const want = [_]struct { at: f64, form: []const u8 }{
        .{ .at = 8, .form = "(since (at-cue call))" },
        .{ .at = 24.25, .form = "(since (at-cue accent 0.25b))" },
        .{ .at = 23, .form = "(since (end close -1b))" },
        .{ .at = 16, .form = "(progress (start close) (end close) :outside clamp)" },
        .{ .at = 24, .form = "(progress (start chorus) (end chorus -4b) :outside extend)" },
        .{ .at = 24, .form = "(since (start chorus))" },
    };
    for (want, 0..) |row, i| {
        const origins = d.lanes[i].origins;
        try testing.expectEqual(@as(usize, 1), origins.len);
        const o = origins[0];
        try testing.expectEqual(try beatTick(row.at), o.from_tick);
        // The span is the DOCUMENT's, not the expression's: the slice is
        // the form exactly as the author wrote it.
        try testing.expectEqualStrings(row.form, source[o.span.start..o.span.end]);
        // The expression keeps its own bytes whole, origins included.
        try testing.expect(std.mem.indexOf(u8, d.lanes[i].expr_src.?, row.form) != null);
        // The landmark and its offset survive as written.
        switch (o.from.edge) {
            .at_cue => try testing.expectEqualStrings(
                if (i == 0) "call" else "accent",
                o.from.target,
            ),
            .end => try testing.expectEqualStrings("close", o.from.target),
            .start => try testing.expectEqualStrings(
                if (i >= 4) "chorus" else "close",
                o.from.target,
            ),
        }
    }

    // `progress` keeps its two ends and the outside rule it named; the
    // first is 0 at `close`'s start and the second is 1 when `chorus`'s
    // end is four beats away.
    const push = d.lanes[3].origins[0];
    try testing.expectEqual(Doc.Origin.Kind.progress, push.kind);
    try testing.expectEqual(Doc.Origin.Outside.clamp, push.outside);
    try testing.expectEqual(try beatTick(24), push.until_tick);
    try testing.expectEqualStrings("close", push.until.?.target);
    const water = d.lanes[4].origins[0];
    try testing.expectEqual(Doc.Origin.Outside.extend, water.outside);
    try testing.expectEqual(try beatTick(48), water.until_tick);
    // A `since` carries no window.
    try testing.expect(push.from.offset == null);
    try testing.expect(d.lanes[0].origins[0].until == null);
    try testing.expectEqual(@as(i64, 0), d.lanes[0].origins[0].until_tick);

    // A compound expression keeps its structure and its one origin.
    try testing.expectEqualStrings("(+ 17 (since (start chorus)))", d.lanes[5].expr_src.?);
    try testing.expectEqualStrings(
        "(since (start chorus))",
        source[d.lanes[5].origins[0].span.start..d.lanes[5].origins[0].span.end],
    );
}

test "fromSjon: origin_invalid — the shapes since and progress do not take" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name close :at 16b :dur 8b)
        \\(lane :name a :kind formula :expr (since))
        \\(lane :name b :kind formula :expr (since (start close) 1b))
        \\(lane :name c :kind formula :expr (progress (start close) (end close)))
        \\(lane :name d :kind formula
        \\  :expr (progress (start close) (end close) :outside sometimes))
        \\(lane :name e :kind formula
        \\  :expr (progress (start close) :outside clamp (end close)))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 5), res.diags.count(.origin_invalid));
    try testing.expectEqual(@as(usize, 5), res.diags.items().len);
    try expectDiag(&res, .origin_invalid, 0, source, "(since)",
        "a since origin is exactly one relation, as in (since (start chorus))");
    try expectDiag(&res, .origin_invalid, 1, source, "(since (start close) 1b)",
        "a since origin is exactly one relation, as in (since (start chorus))");
    try expectDiag(&res, .origin_invalid, 2, source, "(progress (start close) (end close))",
        "a progress origin is two relations and one :outside of clamp or extend, " ++
            "as in (progress (start close) (end close) :outside clamp)");
    try expectDiag(&res, .origin_invalid, 3, source,
        "(progress (start close) (end close) :outside sometimes)",
        "a progress origin is two relations and one :outside of clamp or extend, " ++
            "as in (progress (start close) (end close) :outside clamp)");
    try expectDiag(&res, .origin_invalid, 4, source,
        "(progress (start close) :outside clamp (end close))",
        "a progress origin is two relations and one :outside of clamp or extend, " ++
            "as in (progress (start close) (end close) :outside clamp)");

    // The expression keeps its text; no origin was kept, and the lane says
    // a form was dropped — how the exporter knows it must not be emitted.
    for (res.doc.lanes) |lane| {
        try testing.expect(lane.origins.len == 0);
        try testing.expect(lane.origins_dropped);
        try testing.expect(lane.expr_src != null);
    }
}

test "fromSjon: reference_dangling — a name no form declares inside an :expr" {
    // SJON resolves cross-references in a position slot and says
    // `not_cross_ref`; it never looks inside a walk-opaque expression, so
    // this is the loader's to say — at the target token, and once.
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name close :at 16b :dur 8b)
        \\(cue :name "Drum accent" :id accent :at 24b)
        \\(lane :name a :kind formula :expr (since (start nowhere)))
        \\(lane :name b :kind formula
        \\  :expr (progress (start close) (start nope) :outside clamp))
        \\(lane :name c :kind formula :expr (since (at-cue missing)))
        \\(lane :name d :kind formula :expr (+ 1 (since (end absent))))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 4), res.diags.count(.reference_dangling));
    try testing.expectEqual(@as(usize, 4), res.diags.items().len);
    try expectDiag(&res, .reference_dangling, 0, source, "nowhere",
        "names nowhere, which no section declares");
    try expectDiag(&res, .reference_dangling, 1, source, "nope",
        "names nope, which no section declares");
    try expectDiag(&res, .reference_dangling, 2, source, "missing",
        "names missing, which no cue declares");
    try expectDiag(&res, .reference_dangling, 3, source, "absent",
        "names absent, which no section declares");
    for (res.doc.lanes) |lane| {
        try testing.expect(lane.origins.len == 0);
        try testing.expect(lane.origins_dropped);
    }
}

test "fromSjon: origin_span — a progress window that does not open before it closes" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name verse :at 0b :dur 16b)
        \\(section :name close :at 16b :dur 8b)
        \\(lane :name a :kind formula
        \\  :expr (progress (start close) (start close) :outside clamp))
        \\(lane :name b :kind formula
        \\  :expr (progress (start close) (start verse) :outside extend))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    try testing.expectEqual(@as(usize, 2), res.diags.count(.origin_span));
    try testing.expectEqual(@as(usize, 0), res.diags.count(.position_negative));
    try expectDiag(&res, .origin_span, 0, source,
        "(progress (start close) (start close) :outside clamp)",
        "progress needs a window that opens before it closes");
    try expectDiag(&res, .origin_span, 1, source,
        "(progress (start close) (start verse) :outside extend)",
        "progress needs a window that opens before it closes");
    for (res.doc.lanes) |lane| {
        try testing.expect(lane.origins.len == 0);
        try testing.expect(lane.origins_dropped);
    }
}

test "fromSjon: an origin in a phrase's formula is refused, and an offset rides as it does" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name close :at 16b :dur 8b)
        \\(phrase :name fill :length 4b
        \\  (lane :name inner :kind formula :expr (since (start close))))
        \\(lane :name offset :kind formula :expr (since (start close 1bar)))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    // A phrase starts at its own tick 0 and is placed by a clip: the
    // relation an origin names has nothing to land on, said with the
    // existing message at the relation itself.
    try testing.expectEqual(@as(usize, 1), res.diags.count(.relation_invalid));
    try testing.expectEqual(@as(usize, 1), res.diags.count(.offset_unsupported));
    try expectDiag(&res, .relation_invalid, 0, source, "(start close)",
        "a phrase starts at its own tick 0 and is placed by a clip, so a relation has " ++
            "nothing to land on inside one; write it on the lane that places the phrase");
    // A relation's own offset rules are the relation's: `bar` is refused
    // at the offset token and the origin is dropped.
    try expectDiag(&res, .offset_unsupported, 0, source, "1bar",
        "an offset in this unit is not supported yet; write it in q, t or b: (start close 1bar)");
    try testing.expectEqual(@as(usize, 0), res.doc.phrases[0].lanes[0].origins.len);
    try testing.expect(res.doc.phrases[0].lanes[0].origins_dropped);
    try testing.expectEqual(@as(usize, 0), res.doc.lanes[0].origins.len);
    try testing.expect(res.doc.lanes[0].origins_dropped);
}

test "fromSjon: a relation document the manifest has already refused still lowers as far as it goes" {
    // The walk is total: every one of these says something — through the
    // manifest, through a literal's own reader or through the resolver —
    // and none of them is an assertion. The load's own `Doc.invariants` is
    // the second half of the claim, and `load` runs it.
    const gpa = testing.allocator;
    const refused = [_][]const u8{
        // A `:until` the grid cannot hold, in three units.
        "(section :name a :at 0bar :until 1e999b)",
        "(section :name a :at 0bar :until 1e999q)",
        "(section :name a :at 0bar :until 1e999t)",
        "(section :name a :at 1e999bar :dur 1bar)",
        // An offset no tick can hold, on an edge and on a lane.
        "(section :name a :at 0bar :dur 1bar)(section :name b :at (start a 1e999b) :dur 1bar)",
        "(section :name a :at 0bar :until 1bar)(section :name b :at (end a 1e999t) :dur 1bar)",
        "(cue :name \"c\" :id a :at 0bar)(cue :name \"d\" :at (at-cue a -1e999b))",
        "(section :name a :at 0b :dur 0b)" ++
            "(lane :name g :kind notes (note :at (start a 0b) :dur 0q :key 60))",
        // A cue and a section under one name, each written against the
        // other: two namespaces, one circle.
        "(section :name a :at (at-cue a) :dur 1bar)(cue :name \"c\" :id a :at (start a))",
        // Windows that are empty, by either key and through a relation.
        "(section :name a :at 0b :until 0b)",
        "(section :name a :at 0bar :dur 1bar)" ++
            "(section :name b :at (start a 0bar) :until (end a 0bar))",
        // A section and a cue of one name are two landmarks.
        "(section :name k :at 1b :dur 1b)(cue :name \"k\" :id k :at 2b)" ++
            "(section :name m :at (start k) :dur 1b)(section :name n :at (at-cue k) :dur 1b)",
    };
    for (refused, 0..) |form, i| {
        const source = try std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ tide, form }, 0);
        defer gpa.free(source);
        errdefer std.debug.print("case {d}: {s}\n", .{ i, form });
        var res = try load(gpa, source, null);
        defer res.deinit();
    }

    // …and the last two say what they should: the two landmarks of one
    // name are told apart by the relation's head.
    var res = try load(gpa, tide ++ refused[11], null);
    defer res.deinit();
    try expectSilence(&res);
    try expectWindow(&res.doc, "m", 1, 1);
    try expectWindow(&res.doc, "n", 2, 1);
}

test "fromSjon: a landmark no form declares is SJON's not_cross_ref, and tempura adds nothing" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = tide ++
        \\(section :name wide :at 0b :dur 64b)
        \\(section :name ghost :at (start nowhere) :dur 1b)
        \\(cue :name "g" :at (at-cue nobody))
        \\(lane :name glow :kind curve
        \\  (keyframe :at (end nowhere) :value 1.0))
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    // Three of SJON's, one at each token, and none of tempura's.
    try testing.expectEqual(@as(usize, 3), res.diags.count(.sjon_diagnostic));
    try testing.expectEqual(@as(usize, 3), res.diags.items().len);
    try expectDiag(&res, .sjon_diagnostic, 0, source, "nowhere",
        "form `start` positional argument expects `section-arg`, got `nowhere` " ++
            "(no `(tempura/section :name …)` form declares this name)");

    // The slots are dropped like bad literals; the landmark is untouched.
    try testing.expectEqual(@as(usize, 1), res.doc.sections.len);
    try testing.expectEqual(@as(usize, 0), res.doc.cues.len);
    try testing.expectEqual(@as(usize, 0), res.doc.lanes[0].keyframes.len);
}

test "fromSjon: a second section of one name is SJON's duplicate_cross_ref_target, said once" {
    const gpa = testing.allocator;
    const source: [:0]const u8 = preamble ++
        \\(section :name intro :at 0bar :dur 16bar)
        \\(section :name intro :at 16bar :dur 16bar)
        \\(scene :name outro :at 0b :dur 4b)
    ;
    var res = try load(gpa, source, null);
    defer res.deinit();

    // A section's `:name` is a cross-ref target now, so the duplicate is
    // the manifest's complaint and tempura does not say it twice.
    try testing.expectEqual(@as(usize, 0), res.diags.count(.scene_duplicate));
    try testing.expectEqual(@as(usize, 1), res.diags.count(.sjon_diagnostic));
    try testing.expectEqual(@as(usize, 1), res.diags.items().len);
    try expectDiag(&res, .sjon_diagnostic, 0, source, "intro",
        "duplicate cross-ref name `intro` on form `tempura/section`");
}

/// Every root kind at once, so a sweep over the loader walks every
/// reader: an inline tier of EACH kind — the `(midi/…)` one conducting —
/// with a lane bound to each, native notes, a curve with its own `:cc`,
/// a query, a clip over a phrase, a section, a cue and a pass-through
/// root — with half of the landmarks and of the content written as
/// RELATIONS, so the sweep walks the resolver and the landing too. The
/// two tiers are what pin `releaseTiers`: each owns an arena of its own,
/// which a load that fails after `readTiers` must free.
const sweep_doc: [:0]const u8 =
    \\; every root kind, so the sweep walks every reader
    \\(timeline :title "sweep" :length 2bar :conductor song)
    \\(anchor :id song :kind smf :file "x.mid")
    \\(midi/smf :format 1 :division 480)
    \\(midi/mtrk
    \\  (set-tempo :at 0 :us 500000)
    \\  (time-signature :at 0 :num 4 :denom 4 :clocks 24 :thirty-seconds 8)
    \\  (marker :at 0 :text "top")
    \\  (end-of-track :at 1920))
    \\(midi/mtrk
    \\  (note-on :at 0 :ch 1 :key 60 :vel 100)
    \\  (note-off :at 480 :ch 1 :key 60 :vel 64)
    \\  (end-of-track :at 1920))
    \\(anchor :id mod :kind it :file "y.it")
    \\(it/module
    \\  (it/timing :speed 6 :tempo 125 :highlight [4 16])
    \\  (it/orders 0 end)
    \\  (it/pattern 0 :rows 4 (row 2 (ev 1 :fx "T96"))))
    \\(section :name intro :at 0bar :dur 1bar)
    \\(section :name outro :at (end intro) :until 3bar)
    \\(cue :id drop :name "drop" :at 1bar)
    \\(cue :name "echo" :at (at-cue drop 1b))
    \\(lane :name kick :kind notes
    \\  (note :at 0bar :dur 1q :key 36 :vel 100)
    \\  (note :at (at-cue drop) :dur 1q :key 38 :vel 80)
    \\  (clip :at (end intro) :phrase fill :repeat 2))
    \\(lane :name glow :kind curve :range [0 1] :cc 74
    \\  (keyframe :at (start intro) :value 0)
    \\  (keyframe :at 1bar :value 1 :ease in-cubic))
    \\(lane :name piano :kind notes :from song :track 2 :ch 1)
    \\(lane :name lead :kind notes :from mod :channel 1)
    \\(lane :name hats :kind query :query (euclid 3 8 1))
    \\(phrase :name fill :length 1q
    \\  (lane :name kick :kind notes
    \\    (note :at 0q :dur 1t :key 38)))
    \\; a pacer root, passed through
    \\(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)
;

test "fromSjon.fromSource: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails
    // with error.OutOfMemory and testing.allocator sees no leak; past
    // the last index it succeeds. Bounded by the number of allocations
    // the call makes, which the loop discovers.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = fromSource(failing.allocator(), &schema, sweep_doc, null);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            var res = try result;
            defer res.deinit();
            // The fixture is worth the sweep only if it really walked
            // every reader: it loads clean.
            for (res.diags.items()) |d| {
                std.debug.print("sweep fixture: {t}: {s}\n", .{ d.code, d.message });
            }
            try testing.expectEqual(@as(usize, 0), res.diags.items().len);
            // …and it carried a tier of each kind, which is what makes
            // every index past `readTiers` a test of `releaseTiers`.
            try testing.expectEqual(@as(usize, 1), res.doc.midi.len);
            try testing.expectEqual(@as(usize, 1), res.doc.it.len);
            // …and it really is a document of relations, so the sweep
            // walked the resolver: every settled relation is on it.
            try testing.expectEqual(@as(usize, 2), res.doc.sections.len);
            try testing.expect(res.doc.sections[1].at_rel != null);
            try testing.expectEqualStrings("drop", res.doc.cues[0].id.?);
            try testing.expect(res.doc.cues[1].at_rel != null);
            try testing.expectEqual(@as(usize, 2), res.doc.lanes[0].notes.len);
            try testing.expect(res.doc.lanes[0].notes[1].at_rel != null);
            try testing.expect(res.doc.lanes[0].clips[0].at_rel != null);
            break;
        }
    }
}

/// A document whose relations do NOT all resolve: a circle, a cue and two
/// keyframes that hang off it, two landings the grid refuses, and an
/// offset this build refuses. The report is what this one is for — a
/// sweep over `sweep_doc` never reaches an allocation that spells a
/// relation's complaint.
const report_doc: [:0]const u8 = tide ++
    \\(section :name x :at 0b :until (start y))
    \\(section :name y :at (end x) :dur 1b)
    \\(cue :name "a" :id a :at (at-cue b))
    \\(cue :name "b" :id b :at (at-cue a))
    \\(cue :name "c" :at (at-cue a))
    \\(section :name far :at (start x 1e15q) :dur 1b)
    \\(section :name back :at (start x -1b) :dur 1b)
    \\(lane :name glow :kind curve
    \\  (keyframe :at (end x 1bar) :value 1.0)
    \\  (keyframe :at (at-cue a 1.5t) :value 0.5)
    \\  (keyframe :at (start x 1bar) :value 0.25)
    \\  (keyframe :at (start x 1.5t) :value 0.75))
;

test "fromSjon.fromSource: a relation that cannot resolve is swept for allocation failures too" {
    // Goal: the same proof as the sweep above, over the path that REPORTS
    // — a circle's path is formatted, an unresolved landmark is named,
    // and a refused offset has its relation spelled — at EVERY
    // allocation index, with nothing leaked.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = fromSource(failing.allocator(), &schema, report_doc, null);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
            continue;
        }
        var res = try result;
        defer res.deinit();
        // The fixture is worth the sweep only if it really reported: four
        // on the circle, three that hang off it, and three refused
        // landings — each by its own code.
        try testing.expectEqual(@as(usize, 4), res.diags.count(.reference_cycle));
        try testing.expectEqual(@as(usize, 3), res.diags.count(.reference_unresolved));
        try testing.expectEqual(@as(usize, 1), res.diags.count(.position_negative));
        try testing.expectEqual(@as(usize, 1), res.diags.count(.tick_overflow));
        try testing.expectEqual(@as(usize, 1), res.diags.count(.offset_unsupported));
        try testing.expectEqual(@as(usize, 1), res.diags.count(.position_not_integer));
        break;
    }
}
