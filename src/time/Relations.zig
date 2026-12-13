//! Relations: a position written against a LANDMARK, resolved once per
//! document — `(start close)`, `(end close -1b)`, `(at-cue accent 0.25b)`.
//!
//! A landmark is a section's start edge, a section's end edge, or a cue.
//! A relation names one and lands a signed offset past it, so moving the
//! landmark moves everything written against it. Three rules live here
//! and nowhere else:
//!
//!   * **Dependency order, forward references included.** A landmark may
//!     be written in terms of another that is declared LATER, so nothing
//!     is resolved where it is read. `resolve` takes every landmark's
//!     DEFINITION and settles them on a work-list — a node is ready when
//!     it is a tick, or when the landmark it names has settled, or (a
//!     section closed by `:dur` or `:until`) when its own start has.
//!     Never recursive: what is still waiting when no node can settle is
//!     a cycle or hangs off one, and the resolver says so rather than
//!     following it.
//!   * **One rounding, at the relation.** `q`, `t` and `b` offsets resolve
//!     in integer ticks — a beat is always `4 / d` quarters, whatever the
//!     tempo does — through `Pos.tickFromQuarters`, the one literal
//!     rounding seam. `bar`, `s` and `f` offsets, and a `b` offset whose
//!     landing leaves the meter segment it started in, are
//!     `offset_unsupported` until each is tested on its own. The exporter
//!     quantizes the tick it is handed exactly once more, onto pacer's
//!     lattice (`export/pos.zig`).
//!   * **What is whose complaint.** A landmark no form declares is SJON's
//!     `not_cross_ref`, and a duplicated name is its
//!     `duplicate_cross_ref_target`; this file raises nothing beside them.
//!     Its own codes are `reference_cycle`, `reference_unresolved`,
//!     `bounds_reversed` and `offset_unsupported`, plus the three a
//!     landing shares with a literal: `position_negative`,
//!     `tick_overflow`, and `position_not_integer` for a `t` offset that
//!     is not a whole tick.
//!     `relation_invalid` is the loader's (arity, a document root, a
//!     phrase's lane): a relation that reaches this file is well-formed.
//!
//! Zero-length sections, overlaps and gaps are legal and raise nothing.
//!
//! ## Why this file exists, and why not `time/derive.zig`
//!
//! The Tide brief asks for the resolver "in `src/time/derive.zig`". It
//! cannot live there: `doc/` may not import `time/derive.zig` (the
//! layering rule, `CLAUDE.md`), and `Doc`'s contract is RESOLVED `i64`
//! ticks — the default-length rule, the edit engine, the printer and the
//! residue tail all read them directly. So the resolver sits HERE, on the
//! level of `TimeMap.zig`: a file below `doc/` that imports nothing but
//! `Diag`, `Pos`, `Grid` and `TimeMap`. `doc/fromSjon.zig` runs it once at
//! the end of its tree walk, so a `Doc` carries resolved ticks for
//! relations too and every relation diagnostic is on the load's report;
//! `time/derive.zig` publishes the typed result on `Derived.relations`,
//! built from the finished `Doc` and never recomputed. One resolution per
//! revision, read by every consumer.
//!
//! Memory: `Relation.target` and every name in a definition are BORROWED
//! from the caller (the document's arena). A `Result` owns one arena that
//! holds its tables and nothing else; `deinit` frees it.

const std = @import("std");
const testing = std.testing;

const Diag = @import("../Diag.zig");
const Grid = @import("Grid.zig");
const Pos = @import("Pos.zig");
const TimeMap = @import("TimeMap.zig");

/// Building the landmark tables can only fail the way any allocation can.
/// Every defect of a DOCUMENT is a diagnostic on the returned result.
pub const Error = error{OutOfMemory};

/// Which edge of a landmark a relation lands on — the relation form's
/// head, and the only thing that separates `(start x)` from `(end x)`.
pub const Edge = enum {
    start,
    end,
    at_cue,

    /// The head this edge is written as, and prints back as.
    pub fn head(self: Edge) []const u8 {
        return switch (self) {
            .start => "start",
            .end => "end",
            .at_cue => "at-cue",
        };
    }

    /// The edge a relation form's head names, or null for any other head.
    pub fn ofHead(text: []const u8) ?Edge {
        if (std.mem.eql(u8, text, "start")) return .start;
        if (std.mem.eql(u8, text, "end")) return .end;
        if (std.mem.eql(u8, text, "at-cue")) return .at_cue;
        return null;
    }

    /// Whether a relation with this edge names a cue (by `:id`) rather
    /// than a section (by `:name`).
    pub fn namesCue(self: Edge) bool {
        return self == .at_cue;
    }
};

/// A relation AS AUTHORED: the whole `(start close -1b)` form as a value.
///
/// The authored spelling is kept beside the tick it resolved to, the way
/// a tempo point keeps `:us` / `:qpm`, so a print is faithful rather than
/// merely equivalent: the unit, an omitted offset and the landmark's
/// exact name all survive a round trip. `target` is document text the
/// loader copied into the document's arena.
pub const Relation = struct {
    edge: Edge,
    /// A section's `:name`, or — for `at_cue` alone — a cue's `:id`.
    target: []const u8,
    /// Signed, in the author's unit. Null when the relation has no
    /// offset: `(start close)` and `(start close 0b)` are different
    /// documents even though they land on the same tick.
    offset: ?Pos.Literal,
    /// The whole `(<edge> …)` form.
    span: Diag.Span,
    /// The landmark token.
    target_span: Diag.Span,
    /// The offset token. An EMPTY span when there is no offset.
    offset_span: Diag.Span,

    /// The same relation: the same edge, the same landmark, and the same
    /// offset in the same unit. Spans are not compared — they index the
    /// text a relation was read from, and two layouts of one document are
    /// one document (`Doc.eql`'s rule).
    pub fn eql(a: Relation, b: Relation) bool {
        if (a.edge != b.edge) return false;
        if (!std.mem.eql(u8, a.target, b.target)) return false;
        const x = a.offset orelse return b.offset == null;
        const y = b.offset orelse return false;
        return x.value == y.value and x.unit == y.unit;
    }

    /// What every relation the loader hands out satisfies, asserted
    /// rather than diagnosed — a malformed one is `relation_invalid` and
    /// is never built. Three spans running forward, a landmark that is
    /// not empty, and an offset that is a number (`1e999` is an infinity
    /// SJON can spell; it is refused as `tick_overflow` at the landing).
    pub fn invariants(self: Relation) void {
        spanOk(self.span);
        spanOk(self.target_span);
        spanOk(self.offset_span);
        std.debug.assert(self.target.len > 0);
    }

    /// The relation as the author wrote it — `(start close)`,
    /// `(end close -1b)`, `(at-cue accent 0.25b)` — with an omitted offset
    /// still omitted and an offset in ITS OWN unit, never re-spelled.
    /// The one spelling of a relation: the canonical printer, the residue
    /// tail and every diagnostic message write through here.
    pub fn write(self: Relation, writer: anytype) !void {
        try writer.print("({s} {s}", .{ self.edge.head(), self.target });
        if (self.offset) |off| {
            try writer.writeAll(" ");
            try writeLiteral(writer, off);
        }
        try writer.writeAll(")");
    }

    /// The landmark this relation names, as a message spells it:
    /// `close.start`, `close.end` or `cue accent`.
    pub fn writeLandmark(self: Relation, writer: anytype) !void {
        if (self.edge == .at_cue) {
            try writer.print("cue {s}", .{self.target});
        } else {
            try writer.print("{s}.{s}", .{ self.target, self.edge.head() });
        }
    }
};

/// A literal position or offset as its author wrote it: the shortest
/// decimal that reads back as the same number, in its own unit. An
/// integral value prints without a point, so `-1b` stays `-1b`.
pub fn writeLiteral(writer: anytype, lit: Pos.Literal) !void {
    const exact_int_max: f64 = 9_007_199_254_740_992.0;
    if (@floor(lit.value) == lit.value and @abs(lit.value) < exact_int_max) {
        // An integer under 2^53 is at most 16 digits and a sign.
        try writer.print("{d}", .{@as(i64, @intFromFloat(lit.value))});
    } else {
        try writer.print("{d}", .{lit.value});
    }
    try writer.writeAll(unitText(lit.unit));
}

/// The unit's own spelling, as it follows a number.
pub fn unitText(unit: Pos.Unit) []const u8 {
    return switch (unit) {
        .q => "q",
        .t => "t",
        .bar => "bar",
        .b => "b",
        .s => "s",
        .f => "f",
    };
}

/// A literal that resolved, and where it was written.
pub const Tick = struct {
    at: i64,
    /// The literal's own token. A section end's is where its
    /// `bounds_reversed` is said; empty for a tick handed over without
    /// one.
    span: Diag.Span = .{ .start = 0, .end = 0 },
};

/// A section closed by `:dur`: its length, measured from its own start.
pub const Duration = struct {
    lit: Pos.Literal,
    /// The length in ticks once it has been measured. The loader fills it
    /// in when the start is a literal; a start that is a relation has the
    /// resolver measure it, once that start settles.
    ticks: ?i64,
};

/// How one landmark edge is written.
pub const Definition = union(enum) {
    /// A literal position, already resolved to a tick.
    tick: Tick,
    /// `:dur` — a section end that is this section's own length.
    dur: Duration,
    /// A relation to another landmark.
    rel: Relation,
    /// Refused before it reached the resolver and said there (a malformed
    /// relation, a literal that did not resolve). It never settles, and
    /// is never reported again.
    refused,
};

/// One section's two edges, as the loader read them.
pub const SectionDef = struct {
    name: []const u8,
    /// The `(section …)` form.
    span: Diag.Span,
    start: Definition,
    end: Definition,
};

/// One cue's position. `id` is null for a cue nothing can name; such a
/// cue still resolves here when its `:at` is a relation.
pub const CueDef = struct {
    id: ?[]const u8,
    /// The `(cue …)` form.
    span: Diag.Span,
    at: Definition,
};

/// Every landmark of one document, in document order. Names are borrowed.
pub const Definitions = struct {
    sections: []const SectionDef = &.{},
    cues: []const CueDef = &.{},
};

/// What kept a landmark from settling. A public value: the loader reads it
/// back to decide what to keep — a section whose end is `reversed` stays,
/// empty; any other failure drops the form it belonged to.
pub const Failure = enum {
    /// The landing is before tick 0.
    negative,
    /// The landing is past `Grid.MAX_TICK`, or the offset is not a number
    /// the grid can hold.
    overflow,
    /// A section end that lands before its start.
    reversed,
    /// The offset's unit is not resolved yet, or a beat offset left the
    /// meter segment it started in.
    offset_unsupported,
    /// A `t` offset that is not a whole number of ticks.
    not_integer,
    /// The relation is on a cycle of relations.
    cycle,
    /// The relation names a landmark that never settled.
    unresolved,
    /// The relation names a landmark no form declares. SJON's
    /// `not_cross_ref` has said it; nothing is added.
    dangling,
    /// Refused before the resolver, and said there.
    refused,
    /// A `:dur` the resolver could not measure. The LOADER says this one,
    /// with the same words it gives every bad duration.
    duration,
};

/// One settled landmark edge: the tick, or what kept it.
pub const Node = struct {
    tick: i64 = 0,
    failure: ?Failure = null,

    /// Whether the edge can be landed on.
    pub fn resolved(self: Node) bool {
        return self.failure == null;
    }
};

/// A section's two edges.
pub const SectionMark = struct {
    name: []const u8,
    /// The `(section …)` form — the landmark's declaration.
    span: Diag.Span,
    start: Node,
    end: Node,
    /// The `:dur` that closed it, in ticks; null for a `:until` section.
    /// It is the length even when the end it implies is past the ceiling.
    length: ?i64 = null,
};

/// A cue's position.
pub const CueMark = struct {
    /// Null for a cue that carries no `:id` and so cannot be named.
    id: ?[]const u8,
    /// The `(cue …)` form.
    span: Diag.Span,
    at: Node,
};

/// Every landmark of one document, settled: what a relation written on a
/// lane's content is landed against. Names and spans are BORROWED from the
/// definitions; the arrays are the result's own.
pub const Tables = struct {
    sections: []const SectionMark = &.{},
    cues: []const CueMark = &.{},

    /// The first section declared under `name` — the one SJON's own index
    /// resolves to, later duplicates having been refused. Null when none.
    pub fn section(self: *const Tables, name: []const u8) ?*const SectionMark {
        for (self.sections) |*s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }

    /// The first cue declared under `id`. Null when none.
    pub fn cue(self: *const Tables, id: []const u8) ?*const CueMark {
        for (self.cues) |*c| {
            const declared = c.id orelse continue;
            if (std.mem.eql(u8, declared, id)) return c;
        }
        return null;
    }
};

/// What `resolve` returns: the settled landmarks. `arena` owns the two
/// arrays and `deinit` frees them.
pub const Result = struct {
    tables: Tables,
    arena: std.heap.ArenaAllocator,

    /// Frees the tables. Nothing read out of this outlives it.
    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The result's contract, asserted where it is made: every settled
    /// tick on the grid, and a section that never closes before it opens.
    /// A name is the document's own text and is not asserted: a form whose
    /// `:name` did not read as a symbol reaches here nameless, is no
    /// landmark — nothing can name it — and is still one mark per form.
    pub fn invariants(self: *const Result) void {
        for (self.tables.sections) |s| {
            spanOk(s.span);
            nodeOk(s.start);
            nodeOk(s.end);
            if (s.start.resolved() and s.end.resolved()) {
                std.debug.assert(s.end.tick >= s.start.tick);
            }
        }
        for (self.tables.cues) |c| {
            spanOk(c.span);
            nodeOk(c.at);
        }
    }
};

/// A relation landed: the tick, and the declaration of the landmark it
/// was landed on — what a host shows beside a resolved relation.
pub const Landing = struct {
    tick: i64,
    landmark: Diag.Span,
};

// ---------------------------------------------------------------------
// The landing arithmetic — pure, no allocation
// ---------------------------------------------------------------------

/// A landing's answer: the tick, or what stopped it.
pub const Outcome = union(enum) { tick: i64, failed: Failure };

/// Past this many ticks an offset can never land on a grid whose ceiling
/// is `Grid.MAX_TICK`; it is refused before any narrowing, because SJON
/// can spell `1e999` and `@intFromFloat` past an integer's range is a
/// panic on user input.
const max_offset: f64 = 1e30;

/// Where `rel` lands when its landmark is at `anchor`: the anchor, plus
/// the offset in integer ticks. Pure and total — a document's mistakes are
/// the `Failure`s, never a panic and never a wrap.
///
/// The questions are asked in the order a reader fixes them: a landing
/// before tick 0, then one past the ceiling, then the meter a beat offset
/// has to stay inside.
fn landAt(map: *const TimeMap.TimeMap, rel: Relation, anchor: i64) Outcome {
    const off = rel.offset orelse return .{ .tick = anchor };
    const quarters: f64 = switch (off.unit) {
        // A beat is `4 / d` quarters whatever the tempo does, and `d` is a
        // power of two, so the scaling is exact and the product through
        // the seam is `value × beat_ticks`, rounded once.
        .b => off.value * (4.0 / @as(f64, @floatFromInt(map.barOf(anchor).meter.d))),
        .q => off.value,
        .t => return tickOffset(off.value, anchor),
        .bar, .s, .f => return .{ .failed = .offset_unsupported },
    };
    const delta = Pos.tickFromQuarters(quarters) catch return .{ .failed = .overflow };
    return bounded(anchor, delta, map, off.unit);
}

/// Where an offset lands from a landmark at `anchor`: `landAt` for a
/// caller that holds one offset and no landmark tables — the edit engine,
/// which asks it of the offset it is about to write. The arithmetic a
/// document resolves through is the one a plan is checked against, so a
/// spelling that would not land where the edit asked is refused there
/// rather than written and complained of on reload. Pure, total and
/// allocating nothing, as `landAt` is.
pub fn landFrom(map: *const TimeMap.TimeMap, offset: ?Pos.Literal, anchor: i64) Outcome {
    // `landAt` reads a relation's offset and nothing else of it, so the
    // landmark and spans of this one are unused, and left empty.
    return landAt(map, .{
        .edge = .start,
        .target = "",
        .offset = offset,
        .span = .{ .start = 0, .end = 0 },
        .target_span = .{ .start = 0, .end = 0 },
        .offset_span = .{ .start = 0, .end = 0 },
    }, anchor);
}

/// A `t` offset: a whole number of ticks, or `position_not_integer` —
/// the rule a literal tick has always had.
fn tickOffset(value: f64, anchor: i64) Outcome {
    if (!std.math.isFinite(value) or @abs(value) > max_offset) return .{ .failed = .overflow };
    if (value != @trunc(value)) return .{ .failed = .not_integer };
    return bounded(anchor, @intFromFloat(value), null, .t);
}

/// `anchor + delta` on the grid. `map` is null for a `t` offset, a grid
/// unit no meter can change; a `b` offset has to land in the meter
/// segment it started in.
fn bounded(anchor: i64, delta: i128, map: ?*const TimeMap.TimeMap, unit: Pos.Unit) Outcome {
    const landing: i128 = @as(i128, anchor) + delta;
    if (landing < 0) return .{ .failed = .negative };
    if (landing > Grid.MAX_TICK) return .{ .failed = .overflow };
    const tick: i64 = @intCast(landing);
    // A beat is one length only inside the meter it starts in, and a
    // meter segment is identified by where it starts.
    const conductor = map orelse return .{ .tick = tick };
    if (unit == .b and conductor.barOf(anchor).meter.tick != conductor.barOf(tick).meter.tick) {
        return .{ .failed = .offset_unsupported };
    }
    return .{ .tick = tick };
}

// ---------------------------------------------------------------------
// Resolving the landmarks
// ---------------------------------------------------------------------

/// Settle every landmark of one document, in dependency order, and report
/// what could not settle — once each, in DOCUMENT order, so a report does
/// not depend on the order the work-list happened to settle in.
///
/// `map` is the conductor every literal of the document resolved through
/// (the load's provisional map serves: it answers a `b` exactly as the
/// final one will). `defs` is borrowed for the call; the marks keep its
/// names and spans, so it must outlive the result. A literal's own
/// complaints are the loader's and stay there: what is said here is what
/// only a set of landmarks can earn.
///
/// Caller releases with `deinit()`.
pub fn resolve(
    gpa: std.mem.Allocator,
    map: *const TimeMap.TimeMap,
    defs: Definitions,
    diags: *Diag.List,
) Error!Result {
    const count = 2 * defs.sections.len + defs.cues.len;
    const state = try gpa.alloc(State, count);
    defer gpa.free(state);
    const late = try gpa.alloc(bool, count);
    defer gpa.free(late);
    const scratch = try gpa.alloc(usize, 3 * count);
    defer gpa.free(scratch);
    @memset(state, .pending);

    var work: Work = .{
        .gpa = gpa,
        .map = map,
        .defs = &defs,
        .state = state,
        .late = late,
        .scratch = scratch,
    };
    work.run();
    for (state, late) |s, *l| l.* = (s == .pending);
    try work.classify();
    try work.report(diags);

    var result: Result = .{ .tables = .{}, .arena = .init(gpa) };
    errdefer result.arena.deinit();
    result.tables = try work.marks(result.arena.allocator());
    result.invariants();
    return result;
}

/// A relation written on a lane's content — a keyframe, a note or a clip —
/// landed against the settled landmarks: the tick and the landmark's
/// declaration, or null with the one diagnostic that stopped it.
///
/// The landmark tables are `resolve`'s. A name no form declares is SJON's
/// complaint and answers null in silence; a landmark that never settled is
/// `reference_unresolved` at the relation's span; a landing off the grid,
/// or an offset this build does not resolve, is its own code at its own
/// token. `gpa` is borrowed for the call: it holds the text of a message
/// while the message is formatted, and the list keeps the copy.
pub fn land(
    gpa: std.mem.Allocator,
    tables: *const Tables,
    map: *const TimeMap.TimeMap,
    rel: Relation,
    diags: *Diag.List,
) Error!?Landing {
    rel.invariants();
    const node = nodeOfRelation(tables, rel) orelse return null;
    if (node.failure) |_| {
        try sayUnresolved(gpa, diags, rel);
        return null;
    }
    switch (landAt(map, rel, node.tick)) {
        .tick => |tick| return .{ .tick = tick, .landmark = markOf(tables, rel) },
        .failed => |why| {
            try sayLanding(gpa, diags, rel, why);
            return null;
        },
    }
}

/// The settled edge `rel` names, or null when no form declares it.
fn nodeOfRelation(tables: *const Tables, rel: Relation) ?*const Node {
    if (rel.edge == .at_cue) return &tables.cue(rel.target).?.at;
    const s = tables.section(rel.target) orelse return null;
    return if (rel.edge == .end) &s.end else &s.start;
}

/// The span of the form that declared `rel`'s landmark. `rel` has just
/// been found in `tables`, so the lookup answers.
fn markOf(tables: *const Tables, rel: Relation) Diag.Span {
    if (rel.edge == .at_cue) return tables.cue(rel.target).?.span;
    return tables.section(rel.target).?.span;
}

// ---- the reports ----

/// `relation_invalid`'s four siblings, each at its own token: a landing
/// the grid refuses at the relation, an offset this build refuses at the
/// offset.
fn sayLanding(gpa: std.mem.Allocator, diags: *Diag.List, rel: Relation, why: Failure) Error!void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    writeTo(&text.writer, rel) catch return error.OutOfMemory;
    switch (why) {
        .negative => try diags.add(
            .position_negative,
            .err,
            rel.span,
            "{s} lands before the start of the timeline",
            .{text.written()},
        ),
        .overflow => try diags.add(
            .tick_overflow,
            .err,
            rel.span,
            "{s} lands past the grid ceiling {d}",
            .{ text.written(), Grid.MAX_TICK },
        ),
        .offset_unsupported => {
            // `b` is a resolved unit, so a beat refused here left its meter.
            const why_text = if (rel.offset.?.unit == .b)
                "a beat offset may not cross a meter change"
            else
                "an offset in this unit is not supported yet; write it in q, t or b";
            try diags.add(
                .offset_unsupported,
                .err,
                rel.offset_span,
                "{s}: {s}",
                .{ why_text, text.written() },
            );
        },
        .not_integer => try diags.add(
            .position_not_integer,
            .err,
            rel.offset_span,
            "an offset in t is a whole number of ticks: {s}",
            .{text.written()},
        ),
        // The caller passes a landing's failure, and these four are all there are.
        else => unreachable,
    }
}

fn sayUnresolved(gpa: std.mem.Allocator, diags: *Diag.List, rel: Relation) Error!void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    writeLandmarkTo(&text.writer, rel) catch return error.OutOfMemory;
    try diags.add(
        .reference_unresolved,
        .err,
        rel.span,
        "this relation names {s}, which does not resolve",
        .{text.written()},
    );
}

// An `Allocating` writer fails for exactly one reason, and `WriteFailed`
// IS that failed allocation: the two wrappers name it as one, so every
// report below has the one error set a diagnostic can have.
fn writeTo(writer: anytype, rel: Relation) !void {
    return rel.write(writer);
}

fn writeLandmarkTo(writer: anytype, rel: Relation) !void {
    return rel.writeLandmark(writer);
}

// ---------------------------------------------------------------------
// The work-list
// ---------------------------------------------------------------------

/// A node while it is being settled. `say` is whether the failure is this
/// file's to report: a section dropped with its start, a `:dur` past the
/// ceiling that nothing names, or a landmark SJON already refused is a
/// failure without a report. `tick` is where a reversed end landed.
const Fail = struct { kind: Failure, say: bool, tick: i64 = 0 };
const State = union(enum) { pending: void, tick: i64, failed: Fail };

/// One resolution's scratch. Nodes are numbered in document order: section
/// `i` is `2i` (start) and `2i + 1` (end), cue `j` of `n` sections is
/// `2n + j`. Every slice is `resolve`'s to free.
const Work = struct {
    gpa: std.mem.Allocator,
    map: *const TimeMap.TimeMap,
    defs: *const Definitions,
    state: []State,
    /// Which nodes were still pending when the work-list stopped: the
    /// only nodes the cycle search may walk through.
    late: []bool,
    /// Three rows for the search — a queue, a visited mark and a parent
    /// per node.
    scratch: []usize,

    fn nodeCount(self: *const Work) usize {
        return self.state.len;
    }

    /// Section `i`'s end node: odd, and below the cues'.
    fn isEnd(self: *const Work, k: usize) bool {
        return k % 2 == 1 and k < 2 * self.defs.sections.len;
    }

    fn defOf(self: *const Work, k: usize) Definition {
        const sections = 2 * self.defs.sections.len;
        if (k < sections) {
            const s = self.defs.sections[k / 2];
            return if (k % 2 == 0) s.start else s.end;
        }
        return self.defs.cues[k - sections].at;
    }

    /// The node a relation names, or null when no form declares it. The
    /// FIRST form of a name is the landmark, as it is in SJON's own index;
    /// a second one has already been refused as `duplicate_cross_ref_target`.
    fn targetOf(self: *const Work, rel: Relation) ?usize {
        const sections = 2 * self.defs.sections.len;
        if (rel.edge == .at_cue) {
            for (self.defs.cues, 0..) |c, j| {
                const id = c.id orelse continue;
                if (std.mem.eql(u8, id, rel.target)) return sections + j;
            }
            return null;
        }
        for (self.defs.sections, 0..) |s, i| {
            if (!std.mem.eql(u8, s.name, rel.target)) continue;
            return 2 * i + @intFromBool(rel.edge == .end);
        }
        return null;
    }

    /// Settle everything that can settle. A sweep that settles nothing
    /// ends the loop, and every other sweep settles at least one node, so
    /// there are at most `nodeCount() + 1` of them.
    fn run(self: *Work) void {
        var left = self.nodeCount();
        while (left > 0) {
            const before = left;
            for (0..self.nodeCount()) |k| {
                if (self.state[k] != .pending) continue;
                if (self.step(k)) left -= 1;
            }
            if (left == before) return;
        }
    }

    /// Settle node `k` if it can settle now; true when it did.
    fn step(self: *Work, k: usize) bool {
        const end = self.isEnd(k);
        if (end) switch (self.state[k - 1]) {
            // An end is measured from its start, however it is written.
            .pending => return false,
            // …and a section whose start did not settle takes its end
            // with it, without a word of its own.
            .failed => {
                self.state[k] = .{ .failed = .{ .kind = .unresolved, .say = false } };
                return true;
            },
            .tick => {},
        };
        switch (self.defOf(k)) {
            .tick => |t| self.state[k] = .{ .tick = t.at },
            .refused => self.state[k] = .{ .failed = .{ .kind = .refused, .say = false } },
            .dur => |d| self.stepDur(k, d),
            .rel => |r| {
                if (!self.stepRel(k, r)) return false;
            },
        }
        // Only a tick can close before its section opens; an end that
        // failed is already refused, and is never read as one.
        if (end and self.state[k] == .tick) self.settleEnd(k);
        return true;
    }

    /// A `:dur` end, once its start is a tick: the length measured from
    /// that start, then added to it.
    fn stepDur(self: *Work, k: usize, d: Duration) void {
        const start = self.state[k - 1].tick;
        const measured = d.ticks orelse self.measure(d.lit, start) orelse {
            self.state[k] = .{ .failed = .{ .kind = .duration, .say = false } };
            return;
        };
        // Past the ceiling with nothing naming it is no report — the
        // section keeps its length, as it always has — but no relation
        // may land there.
        const landing: i128 = @as(i128, start) + measured;
        if (landing > Grid.MAX_TICK) {
            self.state[k] = .{ .failed = .{ .kind = .overflow, .say = false } };
            return;
        }
        self.state[k] = .{ .tick = @intCast(landing) };
    }

    /// A duration literal the loader has not measured yet: through the
    /// same `TimeMap.durationTicks` every duration goes through, or null
    /// when it refuses.
    fn measure(self: *const Work, lit: Pos.Literal, start: i64) ?i64 {
        return switch (self.map.durationTicks(lit, start) catch return null) {
            .tick, .inexact => |t| t,
            .err => null,
        };
    }

    /// A relation once its landmark is settled — or the reason it never
    /// will be, which is all it can be told here. False while it waits.
    fn stepRel(self: *Work, k: usize, rel: Relation) bool {
        const target = self.targetOf(rel) orelse {
            self.state[k] = .{ .failed = .{ .kind = .dangling, .say = false } };
            return true;
        };
        switch (self.state[target]) {
            .pending => return false,
            .failed => self.state[k] = .{ .failed = .{ .kind = .unresolved, .say = true } },
            .tick => |anchor| switch (landAt(self.map, rel, anchor)) {
                .tick => |t| self.state[k] = .{ .tick = t },
                .failed => |why| self.state[k] = .{ .failed = .{ .kind = why, .say = true } },
            },
        }
        return true;
    }

    /// A section end that settled before its start is `bounds_reversed`:
    /// refused as a landmark, so nothing lands on a window that closes
    /// before it opens. Its state is a tick, by `step`.
    fn settleEnd(self: *Work, k: usize) void {
        const end = self.state[k].tick;
        if (end >= self.state[k - 1].tick) return;
        self.state[k] = .{ .failed = .{ .kind = .reversed, .say = true, .tick = end } };
    }

    /// Settle what the work-list left. Every node still pending waits on
    /// another pending node, so each is on a cycle of relations or hangs
    /// off one; which, is one bounded walk per relation.
    fn classify(self: *Work) Error!void {
        const path = try self.gpa.alloc(usize, self.nodeCount());
        defer self.gpa.free(path);
        for (0..self.nodeCount()) |k| {
            if (self.state[k] != .pending) continue;
            self.state[k] = .{
                .failed = .{ .kind = self.pendingKind(k, path), .say = self.pendingSays(k) },
            };
        }
    }

    /// Why a still-pending node never settled: `cycle` when the relation
    /// that defines it closes a loop, `unresolved` otherwise.
    fn pendingKind(self: *Work, k: usize, path: []usize) Failure {
        const rel = switch (self.defOf(k)) {
            .rel => |r| r,
            else => return .unresolved, // an end waiting on a start that never settled
        };
        const target = self.targetOf(rel) orelse return .dangling;
        return if (self.walk(target, k, path) != null) .cycle else .unresolved;
    }

    /// Whether a still-pending node's failure is this file's to say: a
    /// relation's always is, except a section end whose own start is what
    /// never settled — that section is dropped with its start.
    fn pendingSays(self: *const Work, k: usize) bool {
        const is_rel = switch (self.defOf(k)) {
            .rel => true,
            else => return false,
        };
        return is_rel and !(self.isEnd(k) and self.state[k - 1] != .tick);
    }

    /// Whether `from` reaches `to` through the nodes that were still
    /// pending, along each one's dependencies — and the path it takes,
    /// `from … to`, written into `path`. Null when it does not.
    ///
    /// A breadth-first search, lowest node first at every branch, so the
    /// path a message carries is the same on every host.
    fn walk(self: *const Work, from: usize, to: usize, path: []usize) ?[]const usize {
        const n = self.nodeCount();
        const queue = self.scratch[0..n];
        const seen = self.scratch[n .. 2 * n];
        const prev = self.scratch[2 * n .. 3 * n];
        @memset(seen, 0);
        queue[0] = from;
        seen[from] = 1;
        prev[from] = from;
        var head: usize = 0;
        var tail: usize = 1;
        // Bounded by the node count: a node enters the queue at most once.
        while (head < tail) : (head += 1) {
            const at = queue[head];
            if (at == to) return trail(from, to, prev, path);
            for (self.dependencies(at)) |maybe| {
                const dep = maybe orelse continue;
                if (!self.late[dep] or seen[dep] != 0) continue;
                seen[dep] = 1;
                prev[dep] = at;
                queue[tail] = dep;
                tail += 1;
            }
        }
        return null;
    }

    /// What node `k`'s definition waits on: a relation's landmark, and —
    /// for a section end, however it is written — the section's own start.
    fn dependencies(self: *const Work, k: usize) [2]?usize {
        const own_start: ?usize = if (self.isEnd(k)) k - 1 else null;
        const target: ?usize = switch (self.defOf(k)) {
            .rel => |rel| self.targetOf(rel),
            else => null,
        };
        return .{ own_start, target };
    }

    /// The walked path `from … to`, read back through the parents.
    fn trail(from: usize, to: usize, prev: []const usize, path: []usize) []const usize {
        var len: usize = 0;
        var at = to;
        // Bounded by the node count: a node is visited once, so the chain
        // of parents ends at `from` — whose parent is itself — within it.
        while (true) {
            path[len] = at;
            len += 1;
            if (at == from) break;
            at = prev[at];
        }
        std.mem.reverse(usize, path[0..len]);
        return path[0..len];
    }

    /// Say what did not settle, once each, in document order.
    fn report(self: *Work, diags: *Diag.List) Error!void {
        const path = try self.gpa.alloc(usize, self.nodeCount());
        defer self.gpa.free(path);
        for (0..self.nodeCount()) |k| {
            const failed = switch (self.state[k]) {
                .failed => |f| if (f.say) f else continue,
                else => continue,
            };
            switch (failed.kind) {
                .reversed => try self.sayReversed(diags, k, failed),
                .cycle => try self.sayCycle(self.gpa, diags, k, path),
                .unresolved => try sayUnresolved(self.gpa, diags, self.defOf(k).rel),
                else => try sayLanding(self.gpa, diags, self.defOf(k).rel, failed.kind),
            }
        }
    }

    /// One `reference_cycle`: the relation at its own span, and the loop it
    /// closes, named from that relation back to itself.
    fn sayCycle(
        self: *Work,
        gpa: std.mem.Allocator,
        diags: *Diag.List,
        k: usize,
        path: []usize,
    ) Error!void {
        const rel = self.defOf(k).rel;
        const walked = self.walk(self.targetOf(rel).?, k, path).?;
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        self.writeNodeTo(&text.writer, k) catch return error.OutOfMemory;
        for (walked) |member| {
            text.writer.writeAll(" → ") catch return error.OutOfMemory;
            self.writeNodeTo(&text.writer, member) catch return error.OutOfMemory;
        }
        try diags.add(
            .reference_cycle,
            .err,
            rel.span,
            "relations wait on each other in a circle: {s}",
            .{text.written()},
        );
    }

    /// A node as a path spells it — the landmark itself, never the
    /// relation that waits on it: `x.start`, `x.end` or `cue k`.
    fn writeNodeTo(self: *const Work, writer: anytype, k: usize) !void {
        const sections = 2 * self.defs.sections.len;
        if (k >= sections) {
            try writer.print("cue {s}", .{self.defs.cues[k - sections].id.?});
            return;
        }
        const section = self.defs.sections[k / 2];
        try writer.print("{s}.{s}", .{ section.name, if (self.isEnd(k)) "end" else "start" });
    }

    /// A section that closes before it opens: said at its end's token.
    fn sayReversed(self: *Work, diags: *Diag.List, k: usize, failed: Fail) Error!void {
        const section = self.defs.sections[k / 2];
        const span = switch (section.end) {
            .rel => |rel| rel.span,
            .tick => |t| t.span,
            // Only a literal or a relation closes a section; `:dur` is a
            // length and can never close one before it opens.
            else => unreachable,
        };
        try diags.add(
            .bounds_reversed,
            .err,
            span,
            "section {s} closes at tick {d}, before it opens at tick {d}",
            .{ section.name, failed.tick, self.state[k - 1].tick },
        );
    }

    /// The settled tables, their arrays in `arena` and their names and
    /// spans borrowed from the definitions.
    fn marks(self: *const Work, arena: std.mem.Allocator) Error!Tables {
        const sections = try arena.alloc(SectionMark, self.defs.sections.len);
        for (self.defs.sections, sections, 0..) |src, *dst, i| {
            dst.* = .{
                .name = src.name,
                .span = src.span,
                .start = publicNode(self.state[2 * i]),
                .end = publicNode(self.state[2 * i + 1]),
                .length = if (src.end == .dur) self.lengthOf(src.end.dur, 2 * i + 1) else null,
            };
        }
        const first = 2 * self.defs.sections.len;
        const cues = try arena.alloc(CueMark, self.defs.cues.len);
        for (self.defs.cues, cues, 0..) |src, *dst, j| {
            dst.* = .{ .id = src.id, .span = src.span, .at = publicNode(self.state[first + j]) };
        }
        return .{ .sections = sections, .cues = cues };
    }

    /// A `:dur` section's length in ticks: the loader's when it measured
    /// one, else what the resolver measured from the settled start.
    fn lengthOf(self: *const Work, d: Duration, k: usize) ?i64 {
        if (d.ticks) |ticks| return ticks;
        const start = switch (self.state[k - 1]) {
            .tick => |t| t,
            else => return null,
        };
        return self.measure(d.lit, start);
    }
};

/// One node as the public value reads it. Nothing is pending by the time
/// the tables are built: the work-list and `classify` settle every node.
fn publicNode(s: State) Node {
    std.debug.assert(s != .pending);
    return switch (s) {
        .pending => .{ .failure = .unresolved },
        .tick => |t| .{ .tick = t },
        .failed => |f| .{ .failure = f.kind },
    };
}

// ---------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------

fn spanOk(span: Diag.Span) void {
    std.debug.assert(span.start <= span.end);
}

fn nodeOk(n: Node) void {
    if (n.resolved()) {
        std.debug.assert(n.tick >= 0);
        std.debug.assert(n.tick <= Grid.MAX_TICK);
    }
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const q = Grid.TPQ;
const bar = 4 * q;

/// The Tide conductor: 120 quarter notes a minute to `16q`, then 166, in
/// `[4 4]` throughout — the tempo break every offset below is asked at.
fn tideMap(gpa: std.mem.Allocator) !TimeMap.Result {
    return TimeMap.derive(
        gpa,
        &.{
            .{ .tick = 0, .tempo = .{ .qpm = 120 } },
            .{ .tick = 16 * q, .tempo = .{ .qpm = 166 } },
        },
        &.{.{ .tick = 0, .n = 4, .d = 4 }},
        13 * bar,
        .hold,
        null,
    );
}

fn sp(start: u32, end: u32) Diag.Span {
    return .{ .start = start, .end = end };
}

fn literal(value: f64, unit: Pos.Unit) Pos.Literal {
    return .{ .value = value, .unit = unit };
}

const Off = struct { f64, Pos.Unit };

/// A relation over the test fixtures' spans: the form at `[20..60)`, the
/// landmark at `[27..32)`, an offset at `[34..44)`.
fn relation(edge: Edge, target: []const u8, offset: ?Off) Relation {
    return relationAt(sp(20, 60), edge, target, offset);
}

fn relationAt(span: Diag.Span, edge: Edge, target: []const u8, offset: ?Off) Relation {
    return .{
        .edge = edge,
        .target = target,
        .offset = if (offset) |o| literal(o[0], o[1]) else null,
        .span = span,
        .target_span = .{ .start = span.start + 7, .end = span.start + 12 },
        .offset_span = if (offset == null) .{ .start = 0, .end = 0 } else .{
            .start = span.start + 14,
            .end = span.start + 24,
        },
    };
}

fn written(buf: []u8, r: Relation) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try r.write(&w);
    return w.buffered();
}

/// One section, `a`, at `16b` closing at `24b` — the tempo break.
///
/// The two fixtures below are container-level consts on purpose, so their
/// arrays are static: a FUNCTION answering `&.{…}` hands back a pointer
/// into its own frame, and the definitions outlive the call that built
/// them.
const anchor_defs = Definitions{ .sections = &.{.{
    .name = "a",
    .span = sp(0, 9),
    .start = .{ .tick = .{ .at = 16 * q } },
    .end = .{ .tick = .{ .at = 24 * q } },
}} };

fn isAt(s: SectionMark, start: i64, end: i64) bool {
    return s.start.resolved() and s.end.resolved() and s.start.tick == start and s.end.tick == end;
}

test "Relations.Relation: the authored spelling writes back as it was written" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "(start close)",
        try written(&buf, relation(.start, "close", null)),
    );
    try testing.expectEqualStrings(
        "(end close -1b)",
        try written(&buf, relation(.end, "close", .{ -1, .b })),
    );
    try testing.expectEqualStrings(
        "(at-cue accent 0.25b)",
        try written(&buf, relation(.at_cue, "accent", .{ 0.25, .b })),
    );
    // An offset keeps ITS unit: a `b` never prints as the `q` it equals,
    // and the number is the shortest one that reads back.
    try testing.expectEqualStrings(
        "(start close 0.5q)",
        try written(&buf, relation(.start, "close", .{ 0.5, .q })),
    );
    try testing.expectEqualStrings(
        "(start close 0.3b)",
        try written(&buf, relation(.start, "close", .{ 0.1 + 0.2, .b })),
    );

    // Equality is edge, landmark, and the offset's value AND unit — never
    // the spans, which index the text the relation was read from.
    const one = relation(.end, "close", .{ -1, .b });
    try testing.expect(one.eql(relationAt(sp(99, 140), .end, "close", .{ -1, .b })));
    try testing.expect(!one.eql(relation(.start, "close", .{ -1, .b })));
    try testing.expect(!one.eql(relation(.end, "shut", .{ -1, .b })));
    try testing.expect(!one.eql(relation(.end, "close", .{ -0.25, .q })));
    try testing.expect(!one.eql(relation(.end, "close", null)));
    try testing.expect(!relation(.end, "close", null).eql(relation(.end, "close", .{ 0, .b })));

    // The head and the edge are one vocabulary, and the landmark's name
    // in a message is `name.edge` or `cue id`.
    try testing.expectEqual(Edge.at_cue, Edge.ofHead("at-cue").?);
    try testing.expect(Edge.ofHead("since") == null);
    var landmark: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&landmark);
    try relation(.end, "close", null).writeLandmark(&w);
    try testing.expectEqualStrings("close.end", w.buffered());
    w.end = 0;
    try relation(.at_cue, "accent", null).writeLandmark(&w);
    try testing.expectEqualStrings("cue accent", w.buffered());
}

/// A landmark that is a literal tick, for a fixture.
fn atTick(at: i64) Definition {
    return .{ .tick = .{ .at = at } };
}

/// A section of a fixture: its name, its form's span and its two edges.
fn sectionDef(name: []const u8, span: Diag.Span, start: Definition, end: Definition) SectionDef {
    return .{ .name = name, .span = span, .start = start, .end = end };
}

/// A cue of a fixture.
fn cueDef(id: ?[]const u8, span: Diag.Span, at: Definition) CueDef {
    return .{ .id = id, .span = span, .at = at };
}

/// `land` with a test's conductor, tables and report bound once, so a case
/// is one line however many of them a test reads.
const Lander = struct {
    gpa: std.mem.Allocator,
    tables: *const Tables,
    map: *const TimeMap.TimeMap,
    diags: *Diag.List,

    fn go(self: Lander, edge: Edge, target: []const u8, offset: ?Off) Error!?Landing {
        return land(self.gpa, self.tables, self.map, relation(edge, target, offset), self.diags);
    }
};

test "Relations.resolve: landmarks settle in dependency order, forward references included" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // Each landmark is written against the one declared AFTER it: `d` on
    // the cue, the cue a beat before `c` closes, `c` two beats after `b`
    // opens and closed by `:dur`, `b` where `a` closes.
    const defs = Definitions{
        .sections = &.{
            sectionDef("a", sp(0, 9), atTick(0), .{
                .dur = .{ .lit = literal(4, .bar), .ticks = 4 * bar },
            }),
            sectionDef("b", sp(10, 19), .{ .rel = relation(.end, "a", null) }, atTick(8 * bar)),
            sectionDef("c", sp(20, 29), .{ .rel = relation(.start, "b", .{ 2, .b }) }, .{
                .dur = .{ .lit = literal(1, .bar), .ticks = null },
            }),
            sectionDef("d", sp(30, 39), .{ .rel = relation(.at_cue, "k", .{ 0.25, .b }) }, .{
                .rel = relation(.start, "d", .{ 4, .b }),
            }),
        },
        .cues = &.{
            cueDef("k", sp(40, 49), .{ .rel = relation(.end, "c", .{ -1, .b }) }),
            cueDef("m", sp(50, 59), atTick(0)),
            cueDef(null, sp(60, 69), .{ .rel = relation(.at_cue, "k", null) }),
        },
    };

    var result = try resolve(gpa, &tide.map, defs, &diags);
    defer result.deinit();
    result.invariants();

    try testing.expectEqual(@as(usize, 0), diags.items().len);
    const t = result.tables;
    try testing.expectEqual(@as(usize, 4), t.sections.len);
    try testing.expectEqual(@as(usize, 3), t.cues.len);
    // a: 0..4bar; b opens at a's close and closes at 8bar.
    try testing.expect(isAt(t.sections[0], 0, 4 * bar));
    try testing.expect(isAt(t.sections[1], 4 * bar, 8 * bar));
    // c: two beats past 4bar, and closed by a `:dur` measured AFTER its
    // relation's start — `1bar` from mid-bar runs to the next bar line, as
    // it always has — so 18b..20b.
    try testing.expect(isAt(t.sections[2], 18 * q, 20 * q));
    try testing.expectEqual(@as(?i64, 2 * q), t.sections[2].length);
    try testing.expectEqual(@as(?i64, null), t.sections[1].length);
    // The cue sits a beat before c closes, at 19b; d opens a sixteenth
    // after it and closes four beats later, on its own start: 19.25b..23.25b.
    try testing.expectEqual(@as(i64, 19 * q), t.cue("k").?.at.tick);
    try testing.expect(isAt(t.sections[3], 77 * q / 4, 93 * q / 4));
    // A cue with no `:id` settles and cannot be named.
    try testing.expectEqual(@as(i64, 19 * q), t.cues[2].at.tick);
    try testing.expect(t.cue("m") != null);
    try testing.expect(t.cue("nowhere") == null);
    try testing.expect(t.section("d") == &t.sections[3]);
    try testing.expect(t.section("nowhere") == null);
}

/// `x` closes where `y` opens and `y` opens where `x` closes; `z` and the
/// cue `k` hang off the cycle; the cue `k2` names itself.
const cycle_defs = Definitions{
    .sections = &.{
        sectionDef("x", sp(0, 9), atTick(0), .{
            .rel = relationAt(sp(100, 120), .start, "y", null),
        }),
        sectionDef("y", sp(10, 19), .{
            .rel = relationAt(sp(200, 220), .end, "x", null),
        }, .{ .dur = .{ .lit = literal(1, .bar), .ticks = bar } }),
        sectionDef("z", sp(20, 29), .{
            .rel = relationAt(sp(300, 320), .start, "y", .{ 1, .b }),
        }, atTick(40 * bar)),
    },
    .cues = &.{
        cueDef("k", sp(40, 49), .{
            .rel = relationAt(sp(400, 420), .end, "x", null),
        }),
        cueDef("k2", sp(50, 59), .{
            .rel = relationAt(sp(500, 520), .at_cue, "k2", null),
        }),
    },
};

test "Relations.resolve: a cycle is one error per relation on it, each naming the whole path" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    var result = try resolve(gpa, &tide.map, cycle_defs, &diags);
    defer result.deinit();

    // Two relations on the cycle and a cue that is a cycle of its own:
    // three errors, at each relation's own span, each naming every
    // landmark of its loop — the full path, from the relation back round
    // to itself.
    try testing.expectEqual(@as(usize, 3), diags.count(.reference_cycle));
    const got = diags.items();
    try testing.expectEqual(Diag.Code.reference_cycle, got[0].code);
    try testing.expectEqual(sp(100, 120), got[0].span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: x.end → y.start → x.end",
        got[0].message,
    );
    try testing.expectEqual(sp(200, 220), got[1].span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: y.start → x.end → y.start",
        got[1].message,
    );
    try testing.expectEqual(sp(500, 520), got[4].span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: cue k2 → cue k2",
        got[4].message,
    );

    // What merely HANGS OFF the cycle is not on it: one
    // `reference_unresolved` each, naming the landmark it waited on, in
    // document order between the cycle's own reports.
    try testing.expectEqual(@as(usize, 2), diags.count(.reference_unresolved));
    try testing.expectEqual(Diag.Code.reference_unresolved, got[2].code);
    try testing.expectEqual(sp(300, 320), got[2].span);
    try testing.expectEqualStrings(
        "this relation names y.start, which does not resolve",
        got[2].message,
    );
    try testing.expectEqualStrings(
        "this relation names x.end, which does not resolve",
        got[3].message,
    );
    try testing.expectEqual(@as(usize, 5), got.len);

    // …and the tables agree: nothing on or off the cycle is a tick, while
    // `x`'s own start — a literal — still is.
    const t = result.tables;
    try testing.expectEqual(Failure.cycle, t.sections[0].end.failure.?);
    try testing.expectEqual(Failure.cycle, t.sections[1].start.failure.?);
    try testing.expectEqual(Failure.unresolved, t.sections[1].end.failure.?);
    try testing.expectEqual(Failure.unresolved, t.sections[2].start.failure.?);
    try testing.expectEqual(Failure.unresolved, t.sections[2].end.failure.?);
    try testing.expectEqual(@as(i64, 0), t.sections[0].start.tick);
    try testing.expectEqual(Failure.unresolved, t.cue("k").?.at.failure.?);
    try testing.expectEqual(Failure.cycle, t.cue("k2").?.at.failure.?);
}

test "Relations.resolve: a section that closes before it opens is bounds_reversed, and stays empty" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // `:until 8b` on a section that opens at `16b`; the same thing written
    // as a relation; a zero-length window, which is legal; and a cue that
    // names the reversed end.
    const defs = Definitions{
        .sections = &.{
            sectionDef("a", sp(0, 9), .{ .tick = .{ .at = 16 * q, .span = sp(12, 14) } }, .{
                .tick = .{ .at = 8 * q, .span = sp(30, 32) },
            }),
            sectionDef("b", sp(40, 49), atTick(16 * q), .{
                .rel = relationAt(sp(60, 80), .start, "a", .{ -1, .b }),
            }),
            sectionDef("c", sp(90, 99), atTick(0), atTick(0)),
        },
        .cues = &.{
            cueDef("k", sp(100, 109), .{ .rel = relationAt(sp(120, 140), .end, "a", null) }),
        },
    };

    var result = try resolve(gpa, &tide.map, defs, &diags);
    defer result.deinit();

    try testing.expectEqual(@as(usize, 2), diags.count(.bounds_reversed));
    const got = diags.items();
    // Said at the END's token: the `:until` literal, then the relation.
    try testing.expectEqual(sp(30, 32), got[0].span);
    try testing.expectEqualStrings(
        "section a closes at tick 369008640, before it opens at tick 738017280",
        got[0].message,
    );
    try testing.expectEqual(sp(60, 80), got[1].span);
    try testing.expectEqualStrings(
        "section b closes at tick 691891200, before it opens at tick 738017280",
        got[1].message,
    );
    // A reversed end is refused as a landmark: the cue does not land on it.
    try testing.expectEqual(@as(usize, 1), diags.count(.reference_unresolved));
    try testing.expectEqualStrings(
        "this relation names a.end, which does not resolve",
        got[2].message,
    );
    try testing.expectEqual(@as(usize, 3), got.len);

    const t = result.tables;
    try testing.expectEqual(Failure.reversed, t.sections[0].end.failure.?);
    try testing.expectEqual(Failure.reversed, t.sections[1].end.failure.?);
    try testing.expectEqual(@as(i64, 16 * q), t.sections[1].start.tick);
    try testing.expect(isAt(t.sections[2], 0, 0));
}

test "Relations.resolve: a :until relation that fails is said at the relation, and is never a reversed end" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // Four sections with literal starts, each closed by a `:until`
    // relation that fails for its own reason. The end is a failure, not a
    // tick, so nothing may read it as one.
    const defs = Definitions{
        .sections = &.{
            sectionDef("wide", sp(0, 9), atTick(0), atTick(64 * q)),
            sectionDef("back", sp(10, 19), atTick(2 * q), .{
                .rel = relationAt(sp(100, 120), .start, "wide", .{ -1, .b }),
            }),
            sectionDef("far", sp(20, 29), atTick(0), .{
                .rel = relationAt(sp(200, 220), .end, "wide", .{ 1e30, .q }),
            }),
            sectionDef("secs", sp(30, 39), atTick(0), .{
                .rel = relationAt(sp(300, 320), .end, "wide", .{ 1, .s }),
            }),
            sectionDef("off", sp(40, 49), atTick(0), .{
                .rel = relationAt(sp(400, 420), .start, "nowhere", null),
            }),
        },
    };

    var result = try resolve(gpa, &tide.map, defs, &diags);
    defer result.deinit();
    result.invariants();

    // Three said, each at its own token; the dangling one is SJON's.
    const got = diags.items();
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(Diag.Code.position_negative, got[0].code);
    try testing.expectEqual(sp(100, 120), got[0].span);
    try testing.expectEqual(Diag.Code.tick_overflow, got[1].code);
    try testing.expectEqual(sp(200, 220), got[1].span);
    try testing.expectEqual(Diag.Code.offset_unsupported, got[2].code);
    try testing.expectEqual(sp(314, 324), got[2].span);
    try testing.expectEqual(@as(usize, 0), diags.count(.bounds_reversed));
    const t = result.tables;
    try testing.expectEqual(Failure.negative, t.sections[1].end.failure.?);
    try testing.expectEqual(Failure.overflow, t.sections[2].end.failure.?);
    try testing.expectEqual(Failure.offset_unsupported, t.sections[3].end.failure.?);
    try testing.expectEqual(Failure.dangling, t.sections[4].end.failure.?);
    for (t.sections) |sec| try testing.expect(sec.start.resolved());
}

test "Relations.resolve: a landing off the grid, a refused offset and a dangling name" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    const defs = Definitions{
        .sections = &.{
            sectionDef("a", sp(0, 9), atTick(2 * q), atTick(4 * q)),
            sectionDef("back", sp(10, 19), .{
                .rel = relationAt(sp(100, 120), .start, "a", .{ -3, .b }),
            }, .{ .dur = .{ .lit = literal(1, .b), .ticks = q } }),
            sectionDef("far", sp(20, 29), .{
                .rel = relationAt(sp(200, 220), .start, "a", .{ 1e30, .q }),
            }, .{ .dur = .{ .lit = literal(1, .b), .ticks = q } }),
            sectionDef("late", sp(30, 39), .{
                .rel = relationAt(sp(300, 320), .start, "a", .{ 1, .s }),
            }, .{ .dur = .{ .lit = literal(1, .b), .ticks = q } }),
            sectionDef("off", sp(40, 49), .{
                .rel = relationAt(sp(400, 420), .start, "nowhere", null),
            }, .{ .dur = .{ .lit = literal(1, .b), .ticks = q } }),
        },
    };

    var result = try resolve(gpa, &tide.map, defs, &diags);
    defer result.deinit();

    const got = diags.items();
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(Diag.Code.position_negative, got[0].code);
    try testing.expectEqual(sp(100, 120), got[0].span);
    try testing.expectEqualStrings(
        "(start a -3b) lands before the start of the timeline",
        got[0].message,
    );
    try testing.expectEqual(Diag.Code.tick_overflow, got[1].code);
    try testing.expectEqual(Diag.Code.offset_unsupported, got[2].code);
    try testing.expectEqual(sp(314, 324), got[2].span);
    try testing.expectEqualStrings(
        "an offset in this unit is not supported yet; write it in q, t or b: (start a 1s)",
        got[2].message,
    );
    // The dangling name is SJON's and only SJON's: the start is not a
    // tick, and its end follows it without a word.
    const t = result.tables;
    try testing.expectEqual(Failure.negative, t.sections[1].start.failure.?);
    try testing.expectEqual(Failure.overflow, t.sections[2].start.failure.?);
    try testing.expectEqual(Failure.offset_unsupported, t.sections[3].start.failure.?);
    try testing.expectEqual(Failure.dangling, t.sections[4].start.failure.?);
    try testing.expectEqual(Failure.unresolved, t.sections[4].end.failure.?);
    // The section each of them would have closed kept its length.
    try testing.expectEqual(@as(?i64, q), t.sections[1].length);
}

test "Relations.land: q, t and b offsets across the tempo break" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var result = try resolve(gpa, &tide.map, anchor_defs, &diags);
    defer result.deinit();
    const l: Lander = .{ .gpa = gpa, .tables = &result.tables, .map = &tide.map, .diags = &diags };
    const map = &tide.map;

    // From `a`'s start, 16b — the tempo break — a beat back and forward.
    const back = (try l.go(.start, "a", .{ -1, .b })).?;
    try testing.expectEqual(@as(i64, 15 * q), back.tick);
    try testing.expectEqual(sp(0, 9), back.landmark);
    const fwd = (try l.go(.start, "a", .{ 1, .b })).?;
    try testing.expectEqual(@as(i64, 17 * q), fwd.tick);
    // Tempo is irrelevant to a beat, and only a beat's SECONDS show it:
    // 0.5 s back at 120, 30/83 s forward at 166.
    try testing.expectApproxEqAbs(
        @as(f64, 0.5),
        map.secondsFromTick(16 * q) - map.secondsFromTick(back.tick),
        1e-9,
    );
    try testing.expectApproxEqAbs(
        30.0 / 83.0,
        map.secondsFromTick(fwd.tick) - map.secondsFromTick(16 * q),
        1e-9,
    );

    // `q` and `t` are the grid's own; three tenths of a beat is exact.
    const half = (try l.go(.start, "a", .{ 0.5, .q })).?;
    try testing.expectEqual(@as(i64, 16 * q + q / 2), half.tick);
    const ticks = (try l.go(.start, "a", .{ 7, .t })).?;
    try testing.expectEqual(@as(i64, 16 * q + 7), ticks.tick);
    const third = (try l.go(.start, "a", .{ -0.3, .b })).?;
    try testing.expectEqual(@as(i64, 16 * q - 13_837_824), third.tick);
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}

test "Relations.land: the units this build refuses, and landings off the grid" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var result = try resolve(gpa, &tide.map, anchor_defs, &diags);
    defer result.deinit();
    const l: Lander = .{ .gpa = gpa, .tables = &result.tables, .map = &tide.map, .diags = &diags };

    // `bar`, `s` and `f` are refused at the offset token.
    for ([_]Pos.Unit{ .bar, .s, .f }, 0..) |unit, i| {
        try testing.expectEqual(@as(?Landing, null), try l.go(.start, "a", .{ 1, unit }));
        const got = diags.items()[i];
        try testing.expectEqual(Diag.Code.offset_unsupported, got.code);
        try testing.expectEqual(Diag.Severity.err, got.severity);
        try testing.expectEqual(sp(34, 44), got.span);
    }
    try testing.expectEqual(@as(usize, 3), diags.items().len);

    // Before tick 0, past the ceiling, and a `t` that is not a whole tick:
    // the first two at the relation, the last at its offset.
    const refused = [_]struct { Off, Diag.Code, Diag.Span }{
        .{ .{ -17, .b }, .position_negative, sp(20, 60) },
        .{ .{ 1e30, .q }, .tick_overflow, sp(20, 60) },
        .{ .{ 1.5, .t }, .position_not_integer, sp(34, 44) },
        .{ .{ 1e999, .t }, .tick_overflow, sp(20, 60) },
    };
    for (refused, 3..) |row, i| {
        try testing.expectEqual(@as(?Landing, null), try l.go(.start, "a", row[0]));
        try testing.expectEqual(row[1], diags.items()[i].code);
        try testing.expectEqual(row[2], diags.items()[i].span);
    }
    try testing.expectEqual(@as(usize, 7), diags.items().len);

    // A landmark nothing declares is SJON's complaint: null, and nothing
    // added — and one that did not settle is `reference_unresolved`.
    try testing.expectEqual(@as(?Landing, null), try l.go(.end, "nowhere", null));
    try testing.expectEqual(@as(usize, 7), diags.items().len);
}

test "Relations.landFrom: one offset from a known anchor, with no landmark tables" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    const at = 16 * q;

    // No offset is the anchor itself; a beat is the meter's, a quarter the
    // grid's and a tick the tick — the three `land` answers above, asked
    // without a table to look a landmark up in.
    try testing.expectEqual(@as(Outcome, .{ .tick = at }), landFrom(&tide.map, null, at));
    try testing.expectEqual(
        @as(Outcome, .{ .tick = 15 * q }),
        landFrom(&tide.map, literal(-1, .b), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .tick = 16 * q + 13_837_824 }),
        landFrom(&tide.map, literal(0.3, .b), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .tick = at + q / 2 }),
        landFrom(&tide.map, literal(0.5, .q), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .tick = at + 7 }),
        landFrom(&tide.map, literal(7, .t), at),
    );

    // …and the four ways a landing fails, each as `land` reports it.
    try testing.expectEqual(
        @as(Outcome, .{ .failed = .negative }),
        landFrom(&tide.map, literal(-17, .b), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .failed = .overflow }),
        landFrom(&tide.map, literal(1e30, .q), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .failed = .not_integer }),
        landFrom(&tide.map, literal(1.5, .t), at),
    );
    try testing.expectEqual(
        @as(Outcome, .{ .failed = .offset_unsupported }),
        landFrom(&tide.map, literal(1, .bar), at),
    );
}

test "Relations.land: a landmark that never settled is reference_unresolved, whatever stopped it" {
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var result = try resolve(gpa, &tide.map, cycle_defs, &diags);
    defer result.deinit();
    const l: Lander = .{ .gpa = gpa, .tables = &result.tables, .map = &tide.map, .diags = &diags };
    const before = diags.items().len;

    // A keyframe on `x.end` — ON the cycle — and one on `y.start`.
    try testing.expectEqual(@as(?Landing, null), try l.go(.end, "x", null));
    try testing.expectEqual(@as(?Landing, null), try l.go(.start, "y", null));
    try testing.expectEqual(before + 2, diags.items().len);
    const got = diags.items()[before..];
    for (got) |d| try testing.expectEqual(Diag.Code.reference_unresolved, d.code);
    try testing.expectEqualStrings(
        "this relation names x.end, which does not resolve",
        got[0].message,
    );
    try testing.expectEqualStrings(
        "this relation names y.start, which does not resolve",
        got[1].message,
    );

    // `x`'s literal start is a tick like any other.
    const fine = (try l.go(.start, "x", .{ 1, .b })).?;
    try testing.expectEqual(@as(i64, q), fine.tick);
    try testing.expectEqual(before + 2, diags.items().len);
}

test "Relations.land: a beat offset may not leave the meter segment it starts in" {
    const gpa = testing.allocator;
    // `[3 4]` to bar 2, then `[4 4]`: bar 2 opens at 6 quarters.
    var mixed = try TimeMap.derive(
        gpa,
        &.{.{ .tick = 0, .tempo = .{ .qpm = 120 } }},
        &.{ .{ .tick = 0, .n = 3, .d = 4 }, .{ .tick = 6 * q, .n = 4, .d = 4 } },
        16 * bar,
        .hold,
        null,
    );
    defer mixed.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    // The landmark opens ON the change, where `[4 4]` does.
    var sections = [_]SectionDef{sectionDef("a", sp(0, 9), atTick(6 * q), atTick(24 * q))};
    var result = try resolve(gpa, &mixed.map, .{ .sections = &sections }, &diags);
    defer result.deinit();
    const l: Lander = .{ .gpa = gpa, .tables = &result.tables, .map = &mixed.map, .diags = &diags };

    // A quarter is a quarter on either side of the change; a beat OFFSET
    // starts in the `[4 4]` the anchor sits in and may not leave it.
    const fwd = (try l.go(.start, "a", .{ 1, .b })).?;
    try testing.expectEqual(@as(i64, 7 * q), fwd.tick);
    const across = (try l.go(.start, "a", .{ -1, .q })).?;
    try testing.expectEqual(@as(i64, 5 * q), across.tick);
    try testing.expectEqual(@as(?Landing, null), try l.go(.start, "a", .{ -1, .b }));
    const got = diags.items()[0];
    try testing.expectEqual(Diag.Code.offset_unsupported, got.code);
    try testing.expectEqualStrings(
        "a beat offset may not cross a meter change: (start a -1b)",
        got.message,
    );
    try testing.expectEqual(sp(34, 44), got.span);

    // Under `[3 4]` a beat is three quarters of the `[4 4]` one.
    sections[0].start = atTick(q);
    var narrow = try resolve(gpa, &mixed.map, .{ .sections = &sections }, &diags);
    defer narrow.deinit();
    const n: Lander = .{ .gpa = gpa, .tables = &narrow.tables, .map = &mixed.map, .diags = &diags };
    const tri = (try n.go(.start, "a", .{ 2, .b })).?;
    try testing.expectEqual(@as(i64, 3 * q), tri.tick);
}

test "Relations.resolve: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails with
    // error.OutOfMemory and testing.allocator sees no leak; past the last
    // index it succeeds. The fixture reports as it resolves — a cycle's
    // path is formatted, two landmarks are said unresolved — so the
    // sweep walks the reporting allocations too, and not only the tables.
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var diags: Diag.List = .init(failing.allocator());
        defer diags.deinit();
        const outcome = resolve(failing.allocator(), &tide.map, cycle_defs, &diags);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, outcome);
            continue;
        }
        var result = try outcome;
        defer result.deinit();
        // The fixture is worth the sweep only if it really reported.
        try testing.expectEqual(@as(usize, 5), diags.items().len);
        break;
    }
}

test "Relations.land: a report that cannot be allocated is OutOfMemory, with nothing leaked" {
    // `land` allocates in exactly one place — the message it reports —
    // so the sweep is over that: each of its allocations refused in turn.
    const gpa = testing.allocator;
    var tide = try tideMap(gpa);
    defer tide.deinit();
    var plain: Diag.List = .init(gpa);
    defer plain.deinit();
    var result = try resolve(gpa, &tide.map, anchor_defs, &plain);
    defer result.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var diags: Diag.List = .init(failing.allocator());
        defer diags.deinit();
        const outcome = land(
            failing.allocator(),
            &result.tables,
            &tide.map,
            relation(.end, "a", .{ 1, .bar }),
            &diags,
        );
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, outcome);
            continue;
        }
        try testing.expectEqual(@as(?Landing, null), try outcome);
        try testing.expectEqual(@as(usize, 1), diags.items().len);
        break;
    }
}
