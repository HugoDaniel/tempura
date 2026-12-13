//! The native operations (plan 07, "The operations", every row that acts
//! on content the document itself holds).
//!
//! One function from a document and an operation to a list of SJON edit
//! actions. It never mutates the document, it never reads a file, and it
//! is total: what it cannot do it refuses, with the span of the form it
//! refused on.

const std = @import("std");
const sjon = @import("sjon");

const Diag = @import("../Diag.zig");
const doc = @import("../doc/doc.zig");
const Grid = @import("../time/Grid.zig");
const Pos = @import("../time/Pos.zig");
const Relations = @import("../time/Relations.zig");
const TimeMap = @import("../time/TimeMap.zig");

const Op = @import("Op.zig");
const Plan = @import("Plan.zig");
const Select = @import("Select.zig");
const Snap = @import("Snap.zig");
const locate = @import("locate.zig");
const ops_quantize = @import("ops_quantize.zig");
const revision_file = @import("revision.zig");
const value = @import("value.zig");

const testing = std.testing;

pub const Error = error{OutOfMemory};

/// Plan `op` over `d`, whose source `tree` is.
///
/// `d` and `tree` are two readings of ONE text: the document's values
/// come from the first and its addresses from the second, joined by the
/// span every `Doc` node carries. Handing in a tree of another document
/// is the one way to make this function say `sjon_diagnostic` about
/// itself.
///
/// The time map comes from the DOCUMENT LAYER (`doc.fromSjon.mapOf`),
/// which is the layer that owns it: a position this plan spells is then
/// the position the canonical printer would have spelled, conductor and
/// all. A caller that already holds the map — one that loaded the
/// document and kept `Result.map` — calls `planWith` and does not pay
/// for a second derive.
pub fn plan(
    gpa: std.mem.Allocator,
    d: *const doc.Doc,
    tree: *const sjon.Ast.Tree,
    op: Op.Op,
) Error!Plan.Plan {
    var map = try doc.fromSjon.mapOf(gpa, d);
    defer map.deinit();
    return planWith(gpa, d, tree, &map, op);
}

/// Plan 03's ceiling over the numbers an operation NAMES, refused
/// before a single action is planned. True = refused.
///
/// Public because there are two plan entries — this file's and
/// `ops_bound`'s, which takes the four operations that reach an
/// anchor's content — and the rule is `Op.offGrid`'s either way. An
/// accepted plan has to be applicable (plan 07's contract), so an
/// operation naming a tick no document could hold is a diagnostic here
/// rather than a panic downstream or an unloadable document afterwards.
pub fn refuseOffGrid(b: *Plan.Builder, op: Op.Op) Error!bool {
    const tick = op.offGrid() orelse return false;
    try refuse(b, tick, "names");
    return true;
}

/// What `wallClockMoves` finds: the moves, and how many of the targets
/// did not keep their second exactly. `moves` is the caller's, freed with
/// the `gpa` it was built with.
const WallClock = struct { moves: []Ctx.Move, inexact: u32 };

/// Where each of `targets` lands when it keeps its SECOND: its second
/// under `before`, read back as a tick under `after` through the clock
/// floor. A target whose second `after` cannot place (past the ceiling)
/// stays where it is and is counted, as is one the floor lands a hair
/// before its second — lossy by construction, which is `wall_clock`'s
/// contract. Pure: the maps and the targets are read, never kept.
fn wallClockMoves(
    gpa: std.mem.Allocator,
    before: *const TimeMap.TimeMap,
    after: *const TimeMap.TimeMap,
    targets: []const Select.Target,
) Error!WallClock {
    var inexact: u32 = 0;
    var moves: std.ArrayList(Ctx.Move) = .empty;
    errdefer moves.deinit(gpa);
    for (targets) |t| {
        const seconds = before.secondsFromTick(t.at);
        const to = after.tickFromSeconds(seconds) catch {
            inexact +|= 1;
            continue;
        };
        if (after.secondsFromTick(to) != seconds) inexact +|= 1;
        try moves.append(gpa, .{ .t = t, .to = to });
    }
    return .{ .moves = try moves.toOwnedSlice(gpa), .inexact = inexact };
}

/// A tempo point as the document will hold it: a `:qpm` is written as an
/// f32 (`value.float`), so a tempo too small for one reloads as `0` —
/// which is what `TimeMap.tempoOk` has to be asked about. Every other
/// point is written as it is.
fn asWritten(p: doc.TempoPoint) doc.TempoPoint {
    return switch (p.tempo) {
        .us => p,
        .qpm => |qpm| .{
            .tick = p.tick,
            .tempo = .{ .qpm = @as(f32, @floatCast(qpm)) },
            .span = p.span,
        },
    };
}

/// A number writer's answer as a plan step: running out of memory rides
/// out, and a number JSON has no spelling for — an infinity in a form
/// being copied (SJON reads `1e999` as one), or an f32 past its range —
/// is a refusal at `span` rather than an action carrying `inf`, which
/// the builder would accept and `apply` could not parse. True when the
/// value was written.
///
/// Public for `refuseOffGrid`'s reason: both plan entries write values,
/// and the rule is one either way.
pub fn spelledOn(b: *Plan.Builder, written: value.NumberError!void, span: Diag.Span) Error!bool {
    written catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFinite => {
            try b.refuse(
                .sjon_diagnostic,
                span,
                "this edit would carry a number JSON cannot spell (an infinity or a NaN); " ++
                    "write a finite one first",
                .{},
            );
            return false;
        },
    };
    return true;
}

fn refuse(b: *Plan.Builder, tick: i64, verb: []const u8) Error!void {
    try b.refuse(
        .tick_overflow,
        .{ .start = 0, .end = 0 },
        "this operation {s} tick {d}, which is off the grid (±{d}): plan 03 makes a position " ++
            "past the ceiling a diagnostic and never a wrap",
        .{ verb, tick, Grid.MAX_TICK },
    );
}

/// `plan`, for a caller that already has the document's map.
///
/// `map` must be the map `d` resolved its positions against —
/// `Result.map`, or `doc.fromSjon.mapOf(gpa, d)`. Another map would
/// spell positions the document does not mean.
pub fn planWith(
    gpa: std.mem.Allocator,
    d: *const doc.Doc,
    tree: *const sjon.Ast.Tree,
    map: *const TimeMap.TimeMap,
    op: Op.Op,
) Error!Plan.Plan {
    d.invariants();
    map.invariants();
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();
    // The plan says which text it was made against (`apply`'s header) — a
    // refused one too, so its spans can be read against the right bytes.
    b.revision = revision_file.revision(tree.source);
    if (try refuseOffGrid(&b, op)) return b.finish();

    var loc: locate.Map = try .init(gpa, tree);
    defer loc.deinit();

    var ctx: Ctx = .{
        .gpa = gpa,
        .arena = b.allocator(),
        .d = d,
        .tree = tree,
        .map = map,
        .loc = &loc,
        .b = &b,
    };
    try ctx.run(op);
    // A destination the plan COMPUTED that is off the grid — recorded
    // where it was met, refused here (see `Ctx.off_grid`).
    if (ctx.off_grid) |tick| try refuse(&b, tick, "would put a position at");
    return b.finish();
}

/// One child of a lane, as both readings see it: where its bytes are and
/// what the document says it is.
const Child = struct {
    slot: u32,
    at: i64,
    kind: Select.Kind,
    item: u32,
    span: Diag.Span,
};

/// What every operation plans against.
const Ctx = struct {
    gpa: std.mem.Allocator,
    /// The plan's arena (`b.allocator()`): what every action carries
    /// and every scratch table lives here until the plan's `deinit`,
    /// and nothing allocated from it is ever freed on its own.
    arena: std.mem.Allocator,
    d: *const doc.Doc,
    tree: *const sjon.Ast.Tree,
    map: *const TimeMap.TimeMap,
    loc: *const locate.Map,
    b: *Plan.Builder,
    /// How many roots this plan has already inserted. A root insert's
    /// index is a slot in the document the plan PRODUCES, so the second
    /// one after a given head lands one further along than the first.
    root_inserts: u32 = 0,
    /// The first destination tick this plan would have WRITTEN that is
    /// off the grid (plan 03's `MAX_TICK`).
    ///
    /// Recorded rather than raised where it is met, for `Op.Reader`'s
    /// reason: every writer sits inside a loop or a list builder with no
    /// room for a refusal, and `planWith` turns it into the one refusal
    /// the plan gets. `Op.offGrid` bounds what the operation NAMED; this
    /// bounds what the plan COMPUTED from it, which is the other half of
    /// "an accepted plan is applicable" — a `retime` whose delta is
    /// itself on the grid still moves a note at 4q past the ceiling.
    off_grid: ?i64 = null,

    fn run(self: *Ctx, op: Op.Op) Error!void {
        switch (op) {
            .insert => |x| try self.insert(x),
            .remove => |x| try self.remove(x.sel),
            .retime => |x| try self.retime(x),
            .revalue => |x| try self.revalue(x),
            .ease => |x| try self.ease(x),
            .resize => |x| try self.resize(x),
            .velocity => |x| try self.velocity(x),
            .transpose => |x| try self.transpose(x),
            .split => |x| try self.split(x),
            .merge => |x| try self.merge(x),
            .duplicate => |x| try self.duplicate(x),
            .stretch => |x| try self.stretch(x),
            .insert_tempo => |x| try self.insertTempo(x),
            .insert_meter => |x| try self.insertMeter(x),
            .rename => |x| try self.rename(x),
            .reorder => |x| try self.reorder(x),
            .retarget => |x| try self.retarget(x),
            .bind => |x| try self.bind(x),
            .unbind => |x| try self.unbind(x),
            // The one operation of plan 07's table that reads an
            // anchor's events: `ops_bound` takes it before this file is
            // reached, and a caller that came straight here is told so
            // rather than handed a silent no-op.
            .materialize => |x| try self.materializeElsewhere(x),
            // Both are a `retime` with a rule for where to, and the
            // rule is `ops_quantize`'s.
            .quantize => |x| try self.quantize(x),
            .nudge => |x| try self.nudge(x),
        }
    }

    // ---- the joins ----

    /// The address of the form whose span is `span`.
    ///
    /// Two things are stopped here rather than answered. A pass-through
    /// pacer form: the studio edits those through pacer's own spans, so an
    /// operation that lands inside one is refused rather than half-done.
    /// And a node under a keyword: every caller then asks `parent` and
    /// `slot` for a container, and those are positional facts about a
    /// note, a lane, a root — a keyword's value has no slot, and is
    /// refused as not a target rather than handed out without one. The
    /// edits that descend through a keyword write through `siteOf`.
    fn where(self: *Ctx, span: Diag.Span) Error!?locate.Where {
        if (try self.refusePassthrough(span)) return null;
        const w = try self.loc.at(self.arena, span) orelse {
            try self.refuseUnaddressable(span);
            return null;
        };
        if (w.site.throughKeyword()) {
            try self.refuseUnderKeyword(span);
            return null;
        }
        return w;
    }

    /// The address of the node whose span is `span`, wherever it sits — a
    /// keyword's value included. The join of the two edits that replace a
    /// LANDMARK TOKEN (`tokenSwaps`): a `retarget`'s and a landmark's
    /// `rename`'s, each landing where the author wrote the token, a
    /// formula lane's `:expr` and a keyframe's `:at` alike (`["expr",1,0,0]`,
    /// `[1,"at",0]`). Null when the span is inside a pass-through pacer
    /// form (refused) or names no node (said by the caller).
    fn siteOf(self: *Ctx, span: Diag.Span) Error!?locate.Site {
        if (try self.refusePassthrough(span)) return null;
        const w = try self.loc.at(self.arena, span);
        return if (w) |got| got.site else null;
    }

    /// Whether `span` lies inside a pass-through pacer form, refusing when
    /// it does.
    fn refusePassthrough(self: *Ctx, span: Diag.Span) Error!bool {
        for (self.d.passthrough) |pt| {
            if (span.start >= pt.span.start and span.end <= pt.span.end) {
                try self.b.refuse(
                    .edit_readonly_passthrough,
                    span,
                    "({s} …) passes through to pacer; tempura does not edit it",
                    .{pt.head},
                );
                return true;
            }
        }
        return false;
    }

    /// An operation asked `where` for a node that is a keyword's value:
    /// nothing a document can say makes it — every `Doc` node an operation
    /// addresses is a positional child or a root — so it is this engine's
    /// own mistake, and it is said out loud rather than answered with a
    /// slot that is not one.
    fn refuseUnderKeyword(self: *Ctx, span: Diag.Span) Error!void {
        try self.b.refuse(
            .sjon_diagnostic,
            span,
            "the form at {d}..{d} sits under a keyword, where only a landmark token is " ++
                "replaced; this operation addresses positional children and roots",
            .{ span.start, span.end },
        );
    }

    /// The document and its tree disagree: a form the `Doc` holds that
    /// the tree cannot address, or one with no container where a
    /// container is needed. Nothing a document can say causes it — a
    /// host that handed in the wrong tree can — and it is said out loud
    /// rather than quietly shortening the plan.
    fn refuseUnaddressable(self: *Ctx, span: Diag.Span) Error!void {
        try self.b.refuse(
            .sjon_diagnostic,
            span,
            "the document and its source tree disagree about the form at {d}..{d}",
            .{ span.start, span.end },
        );
    }

    fn spelled(self: *Ctx, written: value.NumberError!void, span: Diag.Span) Error!bool {
        return spelledOn(self.b, written, span);
    }

    /// The selection's targets, or a refusal: bound content is not
    /// editable here, and an empty selection is nothing to do.
    fn targets(self: *Ctx, sel: Select.Select) Error!?Select.Resolved {
        var r = try Select.resolve(self.gpa, self.d, sel);
        errdefer r.deinit();
        if (r.bound) |span| {
            try self.b.refuse(
                .edit_target_bound,
                span,
                "this lane's content lives in its anchor's file; inline it first",
                .{},
            );
            r.deinit();
            return null;
        }
        if (r.targets.len == 0) {
            try self.b.refuse(
                .edit_range_empty,
                self.selectionSpan(sel),
                "the selection resolved to nothing",
                .{},
            );
            r.deinit();
            return null;
        }
        self.b.summary.targets = @intCast(r.targets.len);
        return r;
    }

    /// Where to point a refusal that has no node: the first lane the
    /// selection named, or the start of the document.
    fn selectionSpan(self: *Ctx, sel: Select.Select) Diag.Span {
        if (sel.lanes) |names| {
            for (names) |name| {
                for (self.d.lanes) |lane| {
                    if (std.mem.eql(u8, lane.name, name)) return lane.span;
                }
            }
        }
        return .{ .start = 0, .end = 0 };
    }

    fn laneByName(self: *Ctx, name: []const u8) ?u32 {
        for (self.d.lanes, 0..) |lane, i| {
            if (std.mem.eql(u8, lane.name, name)) return @intCast(i);
        }
        return null;
    }

    /// Every child of lane `li`, in positional order.
    fn children(self: *Ctx, li: u32) Error!?[]Child {
        const lane = self.d.lanes[li];
        var list: std.ArrayList(Child) = .empty;
        const arena = self.arena;
        for (lane.notes, 0..) |n, i| {
            const w = (try self.where(n.span)) orelse return null;
            try list.append(
                arena,
                .{ .slot = w.slot, .at = n.at, .kind = .note, .item = @intCast(i), .span = n.span },
            );
        }
        for (lane.keyframes, 0..) |k, i| {
            const w = (try self.where(k.span)) orelse return null;
            try list.append(
                arena,
                .{
                    .slot = w.slot,
                    .at = k.at,
                    .kind = .keyframe,
                    .item = @intCast(i),
                    .span = k.span,
                },
            );
        }
        for (lane.clips, 0..) |c, i| {
            const w = (try self.where(c.span)) orelse return null;
            try list.append(
                arena,
                .{ .slot = w.slot, .at = c.at, .kind = .clip, .item = @intCast(i), .span = c.span },
            );
        }
        const out = try list.toOwnedSlice(arena);
        std.sort.insertion(Child, out, {}, bySlot);
        return out;
    }

    /// The span of a note on `key` that `[at, at + dur)` would sound
    /// over, or null — `ignore` is the note being moved, which does not
    /// overlap itself.
    ///
    /// Two notes on one key in one lane cannot overlap (the document's
    /// own `note_overlap`), so an edit that would make them is refused
    /// before it is planned rather than written and complained about.
    fn overlapping(self: *Ctx, li: u32, key: u7, at: i64, dur: i64, ignore: ?Diag.Span) ?Diag.Span {
        if (dur <= 0) return null;
        for (self.d.lanes[li].notes) |n| {
            if (n.key != key or n.dur <= 0) continue;
            if (ignore) |sp| {
                if (n.span.start == sp.start and n.span.end == sp.end) continue;
            }
            if (at < n.at +| n.dur and n.at < at +| dur) return n.span;
        }
        return null;
    }

    /// The tree node of the form whose span is `span`.
    fn nodeOf(self: *Ctx, span: Diag.Span) ?sjon.Ast.NodeIndex {
        return sjon.Edit.nodeAtSpan(self.tree, .{ .start = span.start, .end = span.end });
    }

    /// The source text of `key`'s value on the form at `span`, or null
    /// when the form does not carry that key.
    fn keyText(self: *Ctx, span: Diag.Span, key: []const u8) ?[]const u8 {
        const s = self.tree.spanOf(self.valueNode(span, key) orelse return null);
        return self.tree.source[s.start..s.end];
    }

    /// The span of `key`'s VALUE on the form at `span`: where a refusal
    /// about that key points. Null when the form does not carry it.
    fn keySpan(self: *Ctx, span: Diag.Span, key: []const u8) ?Diag.Span {
        const s = self.tree.spanOf(self.valueNode(span, key) orelse return null);
        return .{ .start = s.start, .end = s.end };
    }

    /// The tree node of `key`'s value on the form at `span`, or null when
    /// the form does not carry that key.
    fn valueNode(self: *Ctx, span: Diag.Span, key: []const u8) ?sjon.Ast.NodeIndex {
        const idx = self.nodeOf(span) orelse return null;
        if (self.tree.tagOf(idx) != .form) return null;
        for (self.tree.formHeader(idx).children) |child| {
            if (self.tree.tagOf(child) != .kvpair) continue;
            const kv = self.tree.kvpairHeader(child);
            if (!std.mem.eql(u8, kv.key, key)) continue;
            return kv.value;
        }
        return null;
    }

    // ---- the value writers ----

    /// A destination tick as the document's own spelling.
    ///
    /// The ONE place a tick this plan computed becomes document text, so
    /// plan 03's ceiling is checked here rather than once per operation.
    /// An off-grid destination is recorded (`off_grid`) and the tick is
    /// clamped for the spelling alone: the actions are about to be
    /// discarded by the refusal `planWith` raises, and a clamp keeps the
    /// printer inside the domain it was built for on the way there.
    fn positionJson(self: *Ctx, tick: i64) Error![]const u8 {
        var at = tick;
        if (@abs(tick) > Grid.MAX_TICK) {
            if (self.off_grid == null) self.off_grid = tick;
            at = if (tick > 0) Grid.MAX_TICK else -Grid.MAX_TICK;
        }
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        try value.position(self.gpa, &out, self.map, at);
        return self.arena.dupe(u8, out.items);
    }

    fn durationJson(self: *Ctx, ticks: i64, at: i64) Error![]const u8 {
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        try value.duration(self.gpa, &out, self.map, ticks, at);
        return self.arena.dupe(u8, out.items);
    }

    fn intJson(self: *Ctx, v: i64) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, "{d}", .{v});
    }

    // ---- the operations ----

    fn insert(self: *Ctx, x: Op.Insert) Error!void {
        if (x.what.isChild()) return self.insertChild(x);
        return self.insertRoot(x.what);
    }

    /// A child goes in at the index that keeps the lane's EXISTING order
    /// (plan 07's risk note: the plan never reorders a document it did
    /// not write), which for a sorted lane is the sorted index.
    fn insertChild(self: *Ctx, x: Op.Insert) Error!void {
        const name = x.lane orelse {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "a {s} goes into a lane, and none was named",
                .{x.what.head()},
            );
            return;
        };
        const li = self.laneByName(name) orelse {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "no lane is named {s}",
                .{name},
            );
            return;
        };
        const lane = self.d.lanes[li];
        if (lane.binding != null) {
            try self.b.refuse(
                .edit_target_bound,
                lane.span,
                "this lane's content lives in its anchor's file; inline it first",
                .{},
            );
            return;
        }
        const lane_where = (try self.where(lane.span)) orelse return;
        const kids = (try self.children(li)) orelse return;

        const at = switch (x.what) {
            .note => |n| n.at,
            .keyframe => |k| k.at,
            .clip => |c| c.at,
            else => unreachable,
        };
        var index: u32 = @intCast(kids.len);
        for (kids, 0..) |kid, i| {
            if (kid.at > at) {
                index = @intCast(i);
                break;
            }
        }

        if (x.what == .note) {
            const n = x.what.note;
            if (self.overlapping(li, n.key, n.at, n.dur, null)) |span| {
                try self.b.refuse(
                    .edit_overlap,
                    span,
                    "a note on key {d} already sounds there",
                    .{n.key},
                );
                return;
            }
        }

        var form = (try self.newForm(x.what)) orelse return;
        defer form.deinit();
        try self.b.insertPositional(lane_where.site, index, try form.done());
    }

    /// A root goes in after the last root of the same head, which is
    /// where a reader expects it and which keeps the document's own
    /// grouping.
    fn insertRoot(self: *Ctx, what: Op.New) Error!void {
        var form = (try self.newForm(what)) orelse return;
        defer form.deinit();
        try self.insertRootAfterHead(what.head(), try form.done());
    }

    /// `insert_root` after the last root spelling `head`, or an append
    /// when the document has none.
    fn insertRootAfterHead(self: *Ctx, head: []const u8, json: []const u8) Error!void {
        var after: ?u32 = null;
        for (self.tree.root, 0..) |root, i| {
            if (self.tree.tagOf(root) != .form) continue;
            if (std.mem.eql(u8, self.tree.formHeader(root).head, head)) after = @intCast(i);
        }
        try self.insertRootBefore(if (after) |i| i + 1 else null, json);
    }

    /// `insert_root` at the CHRONOLOGICAL place among the roots that
    /// `points` are the document's reading of — the tempo or the meter
    /// points, each with its `tick` and its `span`: directly after the
    /// last one whose tick is below `tick`, before the first one when
    /// the new point precedes them all, and after the head's last root
    /// (`insertRootAfterHead`) when the document has none to order
    /// against.
    ///
    /// "After the last root of this head" is not enough for a point: the
    /// map's validation (`TimeMap.derive`) reads the points in DOCUMENT
    /// order and wants each after the previous one, so a point at 1bar
    /// appended after one at 8q is text the reload refuses as
    /// `tempo_map_invalid` — a document the operation wrote and nobody
    /// can load, which is the contract's other half. A point at a tick
    /// one already occupies is the caller's to refuse before it gets
    /// here.
    fn insertRootInOrder(
        self: *Ctx,
        head: []const u8,
        tick: i64,
        points: anytype,
        json: []const u8,
    ) Error!void {
        var after: ?u32 = null;
        var before: ?u32 = null;
        for (points) |p| {
            const w = (try self.where(p.span)) orelse return;
            if (w.parent != null) {
                try self.refuseUnaddressable(p.span);
                return;
            }
            if (p.tick < tick) {
                if (after == null or w.slot > after.?) after = w.slot;
            } else if (before == null or w.slot < before.?) {
                before = w.slot;
            }
        }
        if (after) |i| return self.insertRootBefore(i + 1, json);
        if (before) |i| return self.insertRootBefore(i, json);
        return self.insertRootAfterHead(head, json);
    }

    /// `insert_root` before root `index` of the document as it stands,
    /// or an append for null — and for an index past the last root,
    /// which is the omitted-index spelling (§11.3) and lands where a
    /// re-print would put it: past the document's trailing comments
    /// rather than in front of them.
    fn insertRootBefore(self: *Ctx, index: ?u32, json: []const u8) Error!void {
        const count: u32 = @intCast(self.tree.root.len);
        const at: ?u32 = if (index) |i| (if (i >= count) null else i + self.root_inserts) else null;
        self.root_inserts += 1;
        try self.b.insertRoot(at, json);
    }

    /// The form an `insert` builds, key by key in the schema's own order,
    /// or null after a refusal (a value JSON cannot spell).
    fn newForm(self: *Ctx, what: Op.New) Error!?value.Form {
        var f = try value.Form.init(self.gpa, what.head());
        errdefer f.deinit();
        switch (what) {
            .note => |n| {
                try f.position("at", self.map, n.at);
                try f.duration("dur", self.map, n.dur, n.at);
                try f.integer("key", n.key);
                if (n.vel) |v| try f.integer("vel", v);
                if (n.ch) |c| try f.integer("ch", @as(i64, c) + 1);
                if (n.off_vel) |v| try f.integer("off-vel", v);
            },
            .keyframe => |k| {
                try f.position("at", self.map, k.at);
                const written = f.components("value", k.value, k.ncomp);
                if (!try self.spelled(written, .{ .start = 0, .end = 0 })) {
                    f.deinit();
                    return null;
                }
                if (k.ease) |text| {
                    var out: value.Buf = .empty;
                    defer out.deinit(self.gpa);
                    if (try value.source(self.gpa, &out, text)) try f.raw("ease", out.items);
                }
            },
            .clip => |c| {
                try f.position("at", self.map, c.at);
                try f.symbol("phrase", c.phrase);
                if (c.repeat) |r| try f.integer("repeat", r);
                if (c.offset) |o| try f.duration("offset", self.map, o, c.at);
                if (c.length) |l| try f.duration("length", self.map, l, c.at);
                if (c.transpose) |t| try f.integer("transpose", t);
            },
            .section => |s| {
                try f.symbol("name", s.name);
                try f.position("at", self.map, s.at);
                try f.duration("dur", self.map, s.dur, s.at);
            },
            .cue => |c| {
                try f.string("name", c.name);
                try f.position("at", self.map, c.at);
            },
            .lane => |l| {
                try f.symbol("name", l.name);
                try f.symbol("kind", @tagName(l.kind));
                if (l.target) |t| try f.symbol("target", t);
            },
            .phrase => |p| {
                try f.symbol("name", p.name);
                try f.duration("length", self.map, p.length, 0);
                // Each inner lane's text is copied into the plan's arena,
                // which frees it with the plan: a copy made with `gpa` was
                // lost whenever the append after it ran out of memory.
                var kids: std.ArrayList([]const u8) = .empty;
                defer kids.deinit(self.gpa);
                for (p.lanes) |name| {
                    var inner = try value.Form.init(self.gpa, "lane");
                    defer inner.deinit();
                    try inner.symbol("name", name);
                    try kids.append(self.gpa, try self.arena.dupe(u8, try inner.done()));
                }
                if (kids.items.len > 0) try f.children(kids.items);
            },
        }
        return f;
    }

    /// `remove`: every target out — a child from its lane, a root from
    /// the document. A section or a cue is a LANDMARK, so before anything
    /// is planned the relations that name it are asked for: one the plan
    /// would leave behind stops the whole removal (`refuseInUse`).
    fn remove(self: *Ctx, sel: Select.Select) Error!void {
        var r = (try self.targets(sel)) orelse return;
        defer r.deinit();
        if (try self.refuseInUse(r.targets)) return;
        for (r.targets) |t| {
            const w = (try self.where(t.span)) orelse return;
            if (w.parent) |parent| {
                try self.b.removePositional(parent, w.slot);
            } else {
                try self.b.removeRoot(w.slot);
            }
        }
    }

    /// A section or a cue that relations the plan LEAVES still name is not
    /// deleted out from under them: the reload would say `reference_dangling`
    /// or `not_cross_ref` about every one. A reference whose own form goes
    /// in the same plan does not count — a section removed with the section
    /// it closes on, a keyframe removed with the landmark it sits on — and
    /// an origin's always does, since `remove` never removes a lane.
    ///
    /// Refused on the first such landmark in document order, at its own
    /// form: how many relations stay, then the first of them. True once
    /// refused. Only the two landmark kinds are asked; nothing else is
    /// named by a relation.
    fn refuseInUse(self: *Ctx, removals: []const Select.Target) Error!bool {
        const held = try self.relations();
        var first: ?Select.Target = null;
        var staying: []const Held = &.{};
        for (removals) |t| {
            const left = try self.relationsStaying(held, t, removals);
            if (left.len == 0) continue;
            if (first) |kept| {
                if (kept.span.start < t.span.start) continue;
            }
            first = t;
            staying = left;
        }
        const t = first orelse return false;
        const cue = t.kind == .cue;
        const name = if (cue) self.d.cues[t.item].id.? else self.d.sections[t.item].name;
        var text: std.Io.Writer.Allocating = .init(self.arena);
        const w = &text.writer;
        w.print(
            "{d} relation(s) still name {s} `{s}` and would be left pointing at nothing",
            .{ staying.len, if (cue) "cue" else "section", name },
        ) catch return error.OutOfMemory;
        self.writeReferencesTo(w, staying) catch return error.OutOfMemory;
        try self.b.refuse(.edit_reference_in_use, t.span, "{s}", .{text.written()});
        return true;
    }

    /// The relations that name the landmark `t` is — a section, by either
    /// of its two edges, or a cue by its `:id` — and whose own form no
    /// target removes, in document order: the order a reader meets them
    /// in. Empty for any other kind, and for a cue with no `:id`, which is
    /// a point nothing can name. Arena-owned.
    fn relationsStaying(
        self: *Ctx,
        held: []const Held,
        t: Select.Target,
        removals: []const Select.Target,
    ) Error![]const Held {
        const cue = t.kind == .cue;
        if (!cue and t.kind != .section) return &.{};
        const name = if (cue)
            (self.d.cues[t.item].id orelse return &.{})
        else
            self.d.sections[t.item].name;
        var out: std.ArrayList(Held) = .empty;
        for (held) |h| {
            if (h.rel.edge.namesCue() != cue) continue;
            if (!std.mem.eql(u8, h.rel.target, name)) continue;
            if (among(removals, h.owner) != null) continue;
            try out.append(self.arena, h);
        }
        std.sort.insertion(Held, out.items, {}, byRelationStart);
        return out.toOwnedSlice(self.arena);
    }

    /// How many forms holding a relation a removal's message spells out
    /// before it says how many more there are.
    const shown_most: usize = 3;

    /// The first `shown_most` groups of `held`, each the relations ONE
    /// form holds joined by `and` and the form itself —
    /// ``(start close) and (end close -1b) on lane `zoom` `` — then how
    /// many relations lie past them.
    fn writeReferencesTo(self: *Ctx, w: *std.Io.Writer, held: []const Held) !void {
        var i: usize = 0;
        var groups: usize = 0;
        // Bounded by `held`: every iteration passes over at least one relation.
        while (i < held.len) {
            var j = i + 1;
            // Bounded by `held`: `j` only ever grows.
            while (j < held.len and sameHolder(held[j].owner, held[i].owner)) j += 1;
            if (groups == shown_most) break;
            try w.writeAll(if (groups == 0) ": " else "; ");
            for (held[i..j], 0..) |h, k| {
                if (k > 0) try w.writeAll(" and ");
                try h.rel.write(w);
            }
            try w.writeAll(if (held[i].owner == .origin) " in " else " on ");
            try self.writeOwnerTo(w, held[i].owner);
            groups += 1;
            i = j;
        }
        if (i < held.len) try w.print("; and {d} more", .{held.len - i});
    }

    /// The form that holds `o`'s relation, as a message names it.
    fn writeOwnerTo(self: *Ctx, w: *std.Io.Writer, o: Owner) !void {
        const d = self.d;
        switch (o) {
            .section => |s| try w.print("section `{s}`'s :{s}", .{
                d.sections[s.item].name,
                if (s.end) "until" else "at",
            }),
            // A cue an `(at-cue …)` names always has the `:id`; the display
            // name stands in for the one a defective document lacks.
            .cue => |j| try w.print("cue `{s}`'s :at", .{d.cues[j].id orelse d.cues[j].name}),
            .origin => |g| try w.print("lane `{s}`'s expression", .{d.lanes[g.lane].name}),
            .place => |i| try w.print("the placement of phrase `{s}`", .{d.places[i].phrase}),
            .note,
            .keyframe,
            .clip,
            .event,
            => |s| try w.print("lane `{s}`", .{d.lanes[s.lane].name}),
        }
    }

    fn retime(self: *Ctx, x: Op.Retime) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();

        var moves: std.ArrayList(Move) = .empty;
        defer moves.deinit(self.gpa);
        for (r.targets) |t| {
            const to = if (x.delta) |delta| t.at +| delta else (x.to orelse t.at);
            try moves.append(self.gpa, .{ .t = t, .to = @max(0, to) });
        }
        try self.moveAll(moves.items);
    }

    /// One target and where it goes, plus the duration an operation
    /// wants on it (a `dur-too` quantize) or null for the document's
    /// own.
    const Move = struct {
        t: Select.Target,
        to: i64,
        dur: ?i64 = null,
    };

    /// Plan a whole batch of moves.
    ///
    /// The batch and not one target at a time, because `apply` runs
    /// EVERY removal before ANY insert: an index computed against the
    /// untouched document names the wrong slot — or no slot at all — by
    /// the time the insert is reached. So a lane's moves are planned
    /// together, against a running model of the document the plan
    /// produces, exactly as `duplicate` builds one.
    ///
    /// Within a lane the rule is plan 07's: `set_keyword :at` wherever
    /// the positional order the document already has still holds, so the
    /// node keeps its comments, and a remove + insert only for the
    /// children that no longer fit where they sit. A whole-lane drag
    /// therefore touches no structure at all.
    ///
    /// A batch is also where landmarks move. Every `:at` it writes is
    /// measured against the table of where each landmark will sit once
    /// the WHOLE batch has landed (`afterOf`), and a batch that would
    /// leave a relation stranded or a section closing before it opens is
    /// refused before a single action is planned.
    fn moveAll(self: *Ctx, moves: []const Move) Error!void {
        if (moves.len == 0) return;
        if (try self.refuseOverlaps(moves)) return;

        const shift: Shift = .{ .batch = moves };
        const table = try self.afterOf(shift);
        try self.refuseStranded(&table, shift);
        try self.refuseReversed(&table);
        if (self.b.summary.refused) return;

        // Targets arrive in the plan's order — lanes in document order,
        // then tick — so one lane's moves are contiguous and the roots
        // come last.
        var i: usize = 0;
        while (i < moves.len) {
            const li = moves[i].t.lane orelse {
                try self.moveRoot(moves[i], &table);
                i += 1;
                continue;
            };
            var j = i + 1;
            while (j < moves.len and moves[j].t.lane != null and moves[j].t.lane.? == li) j += 1;
            try self.moveInLane(li, moves[i..j], &table);
            i = j;
        }
    }

    /// A root is not sorted by anything: the document's order is the
    /// author's, and a retime never reorders roots.
    fn moveRoot(self: *Ctx, m: Move, table: *const After) Error!void {
        const w = (try self.where(m.t.span)) orelse return;
        for (try self.writesFor(m, table)) |write| {
            try self.b.setKeyword(w.site, write.key, write.json.?);
        }
    }

    /// Where every child of a lane lands after a batch, and which move
    /// put it there: `by_kid[k]` indexes `moves`, or is null for a child
    /// nothing moved. Null after a refusal. Arena-owned.
    const LaneLanding = struct { finals: []i64, by_kid: []?usize };

    fn laneLanding(self: *Ctx, kids: []const Child, moves: []const Move) Error!?LaneLanding {
        const finals = try self.arena.alloc(i64, kids.len);
        const by_kid = try self.arena.alloc(?usize, kids.len);
        for (kids, finals, by_kid) |kid, *f, *m| {
            f.* = kid.at;
            m.* = null;
        }
        for (moves, 0..) |m, mi| {
            const w = (try self.where(m.t.span)) orelse return null;
            for (kids, 0..) |kid, k| {
                if (kid.slot != w.slot) continue;
                finals[k] = m.to;
                by_kid[k] = mi;
            }
        }
        return .{ .finals = finals, .by_kid = by_kid };
    }

    /// One lane's whole batch: the children that keep their slot
    /// (`keptSlots`) are re-spelled in place, in slot order, and the
    /// rest are relocated.
    fn moveInLane(self: *Ctx, li: u32, moves: []const Move, table: *const After) Error!void {
        const kids = (try self.children(li)) orelse return;
        if (kids.len == 0) return;
        const landed = (try self.laneLanding(kids, moves)) orelse return;
        const moved = try self.arena.alloc(bool, kids.len);
        for (landed.by_kid, moved) |m, *flag| flag.* = m != null;
        const keep = try keptSlots(self.arena, landed.finals, moved);

        for (0..kids.len) |k| {
            const mi = landed.by_kid[k] orelse continue;
            if (!keep[k]) continue;
            const w = (try self.where(moves[mi].t.span)) orelse return;
            for (try self.writesFor(moves[mi], table)) |write| {
                try self.b.setKeyword(w.site, write.key, write.json.?);
            }
        }
        try self.relocateChildren(kids, moves, landed, keep, table);
    }

    /// The children that change slot: every removal, then every insert
    /// against the list the removals leave behind, in ascending
    /// destination so every index is a slot in the list as it stands
    /// when that insert is reached.
    fn relocateChildren(
        self: *Ctx,
        kids: []const Child,
        moves: []const Move,
        landed: LaneLanding,
        keep: []const bool,
        table: *const After,
    ) Error!void {
        var rest: std.ArrayList(i64) = .empty;
        defer rest.deinit(self.gpa);
        var relocated: std.ArrayList(usize) = .empty;
        defer relocated.deinit(self.gpa);
        var parent: ?locate.Site = null;

        for (0..kids.len) |k| {
            if (landed.by_kid[k] == null or keep[k]) {
                try rest.append(self.gpa, landed.finals[k]);
                continue;
            }
            const m = moves[landed.by_kid[k].?];
            const w = (try self.where(m.t.span)) orelse return;
            parent = w.parent orelse {
                try self.refuseUnaddressable(m.t.span);
                return;
            };
            try self.b.removePositional(parent.?, w.slot);
            try relocated.append(self.gpa, k);
        }
        if (relocated.items.len == 0) return;

        std.sort.insertion(usize, relocated.items, @as([]const i64, landed.finals), byFinal);
        for (relocated.items) |k| {
            const m = moves[landed.by_kid[k].?];
            const node = self.nodeOf(m.t.span) orelse {
                try self.refuseUnaddressable(m.t.span);
                return;
            };
            var out: value.Buf = .empty;
            defer out.deinit(self.gpa);
            const writes = try self.writesFor(m, table);
            const copied = value.form(self.gpa, &out, self.tree, node, writes);
            if (!try self.spelled(copied, m.t.span)) return;
            const index = slotAmong(rest.items, m.to);
            try rest.insert(self.gpa, index, m.to);
            try self.b.insertPositional(parent.?, index, out.items);
        }
    }

    /// The keys whose value is a DURATION measured from its form's own
    /// `:at` — the ones a move can silently change the meaning of.
    const duration_keys = [_][]const u8{ "dur", "offset", "length" };

    /// Whether `head` names one of the two forms whose `:at` is a
    /// `grid-position` — the only forms that refuse the frame unit, so
    /// the only ones an edit must spell frame-free however frame-fluent
    /// the document is. The schema says this first; this is the edit
    /// engine's own statement of the same rule, spelled where it writes.
    fn isMapPoint(head: []const u8) bool {
        return std.mem.eql(u8, head, "tempo-point") or std.mem.eql(u8, head, "meter-point");
    }

    /// Everything a move writes on its form: the new `:at`, the duration
    /// the operation asked for, and the durations whose SPELLING has to
    /// follow the anchor.
    ///
    /// ONE list, so the in-place branch and the rebuild write exactly the
    /// same thing and neither writes a key twice: `:dur 1bar` on a note
    /// at a bar line is four quarters and the same four bytes one quarter
    /// later are three, so a duration is re-read AT ITS NEW ANCHOR and
    /// written out again only when it would come back a different tick.
    ///
    /// The `:at` is the relation the position was WRITTEN as when it was
    /// one — the offset moves and the landmark stays named — and a
    /// section's end is written through the closing it was written with
    /// (`endWrite`). `table` is where every landmark sits once the plan
    /// has landed.
    fn writesFor(self: *Ctx, m: Move, table: *const After) Error![]value.Override {
        var out: std.ArrayList(value.Override) = .empty;
        const arena = self.arena;
        if (m.to != m.t.at) {
            const at = (try self.atJson(m.t, m.to, table)) orelse return out.toOwnedSlice(arena);
            try out.append(arena, .{ .key = "at", .json = at });
        }
        const asked = self.durKeyOf(m.t);
        for (duration_keys) |key| {
            if (m.dur) |d| {
                if (asked != null and std.mem.eql(u8, asked.?, key)) {
                    const write = try self.lengthWrite(m, @max(0, d), key, table);
                    if (write) |w| {
                        try out.append(arena, w);
                        continue;
                    }
                }
            }
            // An anchor that did not move cannot change what a duration
            // spelled against it means.
            if (m.to == m.t.at) continue;
            if (try self.driftJson(m.t, key, m.to)) |json| {
                try out.append(arena, .{ .key = key, .json = json });
            }
        }
        return out.toOwnedSlice(arena);
    }

    /// The write for a length an operation ASKED of its target (a
    /// `dur-too` quantize, a `resize`), or null when it is the length the
    /// target already has. A `:dur` is compared as a length; a `:until`
    /// end is FIXED, so a section that moves keeps its length only by
    /// writing the end even at the same duration.
    fn lengthWrite(
        self: *Ctx,
        m: Move,
        length: i64,
        key: []const u8,
        table: *const After,
    ) Error!?value.Override {
        if (m.t.kind != .section) {
            if (length == m.t.dur) return null;
            return .{ .key = key, .json = try self.durationJson(length, m.to) };
        }
        const fixed = self.d.sections[m.t.item].until != null;
        const moved = m.to != m.t.at;
        const same = length == m.t.dur and !(fixed and moved);
        if (same) return null;
        return self.endWrite(m.t, m.to, length, table);
    }

    /// Which key says how long this target lasts — and only when the
    /// document SPELLS it: a clip's window is the phrase's length times
    /// `:repeat` unless it says otherwise, and writing that out would fix
    /// a number the document left to the phrase. A placement's the same,
    /// and a section's is decided by its closing (`endWrite`).
    fn durKeyOf(self: *Ctx, t: Select.Target) ?[]const u8 {
        return switch (t.kind) {
            .note, .section => "dur",
            .clip => if (self.keyText(t.span, "length") != null) "length" else null,
            .keyframe, .cue, .place => null,
        };
    }

    /// Refuse a batch that would sound two notes on one key at once.
    ///
    /// The whole batch at once, because a plan collides with ITSELF: two
    /// notes quantizing onto one line overlap each other and neither
    /// overlaps anything in the document as it stands. Two notes that
    /// already overlap before the edit are the document's own
    /// `note_overlap` and not this operation's business.
    ///
    /// Answers whether it refused.
    fn refuseOverlaps(self: *Ctx, moves: []const Move) Error!bool {
        var seen: std.ArrayList(u32) = .empty;
        defer seen.deinit(self.gpa);
        for (moves) |m| {
            if (m.t.kind != .note) continue;
            const li = m.t.lane orelse continue;
            var already = false;
            for (seen.items) |one| {
                if (one == li) already = true;
            }
            if (already) continue;
            try seen.append(self.gpa, li);
            if (try self.refuseLaneOverlaps(li, moves)) return true;
        }
        return false;
    }

    fn refuseLaneOverlaps(self: *Ctx, li: u32, moves: []const Move) Error!bool {
        const notes = self.d.lanes[li].notes;
        if (notes.len == 0) return false;
        const arena = self.arena;
        const at = try arena.alloc(i64, notes.len);
        const dur = try arena.alloc(i64, notes.len);
        const moving = try arena.alloc(bool, notes.len);
        for (notes, at, dur, moving) |n, *x, *d, *mv| {
            x.* = n.at;
            d.* = n.dur;
            mv.* = false;
        }
        for (moves) |m| {
            if (m.t.kind != .note) continue;
            if ((m.t.lane orelse continue) != li or m.t.item >= notes.len) continue;
            at[m.t.item] = m.to;
            dur[m.t.item] = m.dur orelse notes[m.t.item].dur;
            moving[m.t.item] = true;
        }
        for (notes, 0..) |x, i| {
            if (dur[i] <= 0) continue;
            for (notes[i + 1 ..], i + 1..) |y, j| {
                if (y.key != x.key or dur[j] <= 0) continue;
                if (!moving[i] and !moving[j]) continue;
                if (at[i] >= at[j] +| dur[j] or at[j] >= at[i] +| dur[i]) continue;
                // Name the one that is NOT moving, which is the obstacle
                // a musician sees; when both move, the later of the two.
                const obstacle = if (!moving[j]) y.span else if (!moving[i]) x.span else y.span;
                try self.b.refuse(
                    .edit_overlap,
                    obstacle,
                    "this edit would sound two notes on key {d} at once",
                    .{x.key},
                );
                return true;
            }
        }
        return false;
    }

    /// `key`'s value re-spelled for an anchor at `to`, or null when the
    /// bytes already there still mean the same tick.
    fn driftJson(self: *Ctx, t: Select.Target, key: []const u8, to: i64) Error!?[]const u8 {
        const text = self.keyText(t.span, key) orelse return null;
        const lit = switch (Pos.parse(text)) {
            .ok => |l| l,
            .err => return null,
        };
        const was = switch (self.map.durationTicks(lit, t.at) catch return null) {
            // An inexact landing is its tick — the floored tick stands.
            .tick, .inexact => |v| v,
            .err => return null,
        };
        const now = switch (self.map.durationTicks(lit, to) catch return null) {
            .tick, .inexact => |v| v,
            .err => return null,
        };
        if (was == now) return null;
        return try self.durationJson(was, to);
    }

    // ---- landmarks ----
    //
    // A position written against a landmark — `(start chorus -1b)` — is
    // not a tick the edit engine may re-spell: the tick alone cannot say
    // what it was written against, and a literal would be left behind by
    // the next move of the landmark. A move edits the OFFSET; a landmark
    // that moves takes its dependents with it without touching their text.

    /// The relation a target's position was WRITTEN as, or null when it
    /// is a literal.
    fn relationOf(self: *Ctx, t: Select.Target) ?doc.Relation {
        return switch (t.kind) {
            .note => self.d.lanes[t.lane.?].notes[t.item].at_rel,
            .keyframe => self.d.lanes[t.lane.?].keyframes[t.item].at_rel,
            .clip => self.d.lanes[t.lane.?].clips[t.item].at_rel,
            .section => self.d.sections[t.item].at_rel,
            .cue => self.d.cues[t.item].at_rel,
            .place => self.d.places[t.item].at_rel,
        };
    }

    /// The `:at` a move writes on `t`: the relation it was written as,
    /// its offset moved to land on `to`, or a literal by the printer's
    /// rule. Null when nothing is to be written — the offset already lands
    /// there, or the plan was refused. `table` is where every landmark
    /// sits once the plan has landed.
    fn atJson(self: *Ctx, t: Select.Target, to: i64, table: *const After) Error!?[]const u8 {
        const rel = self.relationOf(t) orelse return try self.positionJson(to);
        const anchor = table.landmark(self.d, rel) orelse return try self.positionJson(to);
        return self.offsetJson(rel, t.at, to, anchor);
    }

    /// `rel` re-spelled to land on `to` from a landmark at `anchor`, where
    /// it landed on `was` before. What was written is preserved: an offset
    /// the relation HAS keeps its unit and takes the move in it — a
    /// written `0b` stays `0b` — and one it lacks is gained only now.
    ///
    /// Null when that offset is already the one it has (nothing to write)
    /// or after a refusal.
    fn offsetJson(self: *Ctx, rel: doc.Relation, was: i64, to: i64, anchor: i64) Error!?[]const u8 {
        const now = landmarkNow(self.d, rel) orelse return try self.positionJson(to);
        if (to -| anchor == was -| now) return null;
        var moved = rel;
        const ticks = to -| anchor;
        if (rel.offset) |old| {
            // A unit this build resolves no offset in cannot keep one: the
            // loader's own words, at the offset.
            const number = self.offsetValue(old.unit, ticks, anchor) orelse {
                try self.refuseLanding(.offset_unsupported, rel, rel.offset_span);
                return null;
            };
            moved.offset = .{ .value = number, .unit = old.unit };
        } else {
            moved.offset = self.gainedOffset(ticks, anchor);
        }
        try self.checkOffset(moved, to, anchor);
        if (self.b.summary.refused) return null;
        return self.relationJson(moved);
    }

    /// `ticks` as a number of `unit` measured at `anchor`, or null for a
    /// unit this build resolves no offset in (`bar`, `s`, `f`). A beat is
    /// the meter's own length at the anchor, a quarter the grid's, a tick
    /// the tick.
    fn offsetValue(self: *Ctx, unit: Pos.Unit, ticks: i64, anchor: i64) ?f64 {
        const scaled: f64 = @floatFromInt(ticks);
        return switch (unit) {
            .t => scaled,
            .q => scaled / @as(f64, @floatFromInt(Grid.TPQ)),
            .b => scaled / @as(f64, @floatFromInt(self.beatAt(anchor))),
            .bar, .s, .f => null,
        };
    }

    /// One beat of the meter in force at `anchor`, in ticks.
    fn beatAt(self: *Ctx, anchor: i64) i64 {
        return Grid.beatTicks(self.map.barOf(anchor).meter.d);
    }

    /// The offset a relation with none GAINS: in beats while that is a
    /// decimal of at most three digits — `1b`, `0.5b`, `0.125b` — and
    /// otherwise in ticks, which are short, exact and the same whatever
    /// the meter or the tick. The number itself is the shortest decimal
    /// that reads back (`Relation.write`).
    fn gainedOffset(self: *Ctx, ticks: i64, anchor: i64) Pos.Literal {
        const one_beat = self.beatAt(anchor);
        if (@rem(@as(i128, ticks) * 1000, one_beat) == 0) {
            const beats = @as(f64, @floatFromInt(ticks)) / @as(f64, @floatFromInt(one_beat));
            return .{ .value = beats, .unit = .b };
        }
        return .{ .value = @floatFromInt(ticks), .unit = .t };
    }

    /// The offset about to be written must land on EXACTLY the tick the
    /// edit asked for — the arithmetic the document resolves through,
    /// asked before anything is. A failure is the loader's own code, said
    /// at that offset; a `b` or `q` decimal too fine for its unit (a tick
    /// in ten quadrillion) is `edit_inexact`, the engine's own word for a
    /// landing it cannot make exactly.
    fn checkOffset(self: *Ctx, moved: doc.Relation, to: i64, anchor: i64) Error!void {
        const token = offsetToken(moved);
        switch (Relations.landFrom(self.map, moved.offset, anchor)) {
            .tick => |landed| if (landed != to) {
                try self.b.refuse(
                    .edit_inexact,
                    token,
                    "this offset cannot be spelled to land on tick {d}: a {s} literal has fewer " ++
                        "digits than that; move by a whole number of them",
                    .{ to, Relations.unitText(moved.offset.?.unit) },
                );
            },
            .failed => |why| try self.refuseLanding(why, moved, token),
        }
    }

    /// A relation that cannot land where the plan puts it: the loader's
    /// code for that fact and the loader's sentence, at `token` — the
    /// offset the plan is about to write when it writes one, and the
    /// loader's own token when the plan leaves the relation as written —
    /// so a host shows the same complaint before the edit as the reload
    /// would after it.
    fn refuseLanding(
        self: *Ctx,
        why: Relations.Failure,
        rel: doc.Relation,
        token: Diag.Span,
    ) Error!void {
        var text: std.Io.Writer.Allocating = .init(self.arena);
        rel.write(&text.writer) catch return error.OutOfMemory;
        const shown = text.written();
        switch (why) {
            .negative => try self.b.refuse(
                .position_negative,
                token,
                "{s} would land before the start of the timeline",
                .{shown},
            ),
            .overflow => try self.b.refuse(
                .tick_overflow,
                token,
                "{s} would land past the grid ceiling {d}",
                .{ shown, Grid.MAX_TICK },
            ),
            // `b` is a resolved unit, so a beat refused here left its meter.
            .offset_unsupported => {
                const reason = if (rel.offset.?.unit == .b)
                    "a beat offset may not cross a meter change"
                else
                    "an offset in this unit is not supported yet; write it in q, t or b";
                try self.b.refuse(.offset_unsupported, token, "{s}: {s}", .{ reason, shown });
            },
            .not_integer => try self.b.refuse(
                .position_not_integer,
                token,
                "an offset in t is a whole number of ticks: {s}",
                .{shown},
            ),
            // The landing arithmetic answers with these four and no others.
            else => unreachable,
        }
    }

    /// A relation as the JSON an action carries: its text by the one
    /// spelling (`Relation.write`), through the SJON bridge. Null after a
    /// refusal — text this engine wrote itself is always one value.
    fn relationJson(self: *Ctx, rel: doc.Relation) Error!?[]const u8 {
        var text: std.Io.Writer.Allocating = .init(self.arena);
        rel.write(&text.writer) catch return error.OutOfMemory;
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        if (!try value.source(self.gpa, &out, text.written())) {
            try self.b.refuse(
                .sjon_diagnostic,
                rel.span,
                "{s} is not one value an action can carry",
                .{text.written()},
            );
            return null;
        }
        return try self.arena.dupe(u8, out.items);
    }

    /// The one write that puts a section's END at `at + dur`, through the
    /// closing the section was WRITTEN with: `:dur` stays `:dur`, a literal
    /// `:until` is re-spelled as a position, and a relational `:until`
    /// keeps its relation and takes the offset that lands there. The
    /// schema wants exactly one of the two keys, so a `:dur` written onto
    /// a `:until` section is a document that does not load. Null after a
    /// refusal, or when the relation's offset already lands there.
    fn endWrite(
        self: *Ctx,
        t: Select.Target,
        at: i64,
        dur: i64,
        table: *const After,
    ) Error!?value.Override {
        const end = at +| dur;
        const s = self.d.sections[t.item];
        const until = s.until orelse
            return .{ .key = "dur", .json = try self.durationJson(dur, at) };
        switch (until) {
            .literal => return .{ .key = "until", .json = try self.positionJson(end) },
            .relation => |rel| {
                const anchor = table.landmark(self.d, rel) orelse
                    return .{ .key = "until", .json = try self.positionJson(end) };
                const was = t.at +| t.dur;
                const json = (try self.offsetJson(rel, was, end, anchor)) orelse return null;
                return .{ .key = "until", .json = json };
            },
        }
    }

    /// The landmark table for a plan that moves things by `shift`: every
    /// edge at the tick it will sit at once the plan has landed. The plan
    /// sets the forms it names; everything written against them follows
    /// (`settle`) — through the relations the plan leaves them with, a
    /// retarget's rewrites included. Arena-owned.
    fn afterOf(self: *Ctx, shift: Shift) Error!After {
        const d = self.d;
        const arena = self.arena;
        const start = try arena.alloc(i64, d.sections.len);
        const end = try arena.alloc(i64, d.sections.len);
        const cue = try arena.alloc(i64, d.cues.len);
        const section_moves = try arena.alloc(?Move, d.sections.len);
        const cue_moves = try arena.alloc(?Move, d.cues.len);
        for (d.sections, 0..) |s, i| {
            section_moves[i] = try self.shifted(shift, sectionTarget(i, s));
            start[i] = if (section_moves[i]) |m| m.to else s.at;
            end[i] = s.at +| s.dur;
        }
        for (d.cues, 0..) |c, j| {
            cue_moves[j] = try self.shifted(shift, cueTarget(j, c));
            cue[j] = if (cue_moves[j]) |m| m.to else c.at;
        }
        var table = After{ .start = start, .end = end, .cue = cue };
        try self.settle(&table, section_moves, cue_moves, shift);
        return table;
    }

    /// Where `t` lands under `shift` and how long it is asked to be (null:
    /// unchanged) — or null when the shift does not move it.
    fn shifted(self: *Ctx, shift: Shift, t: Select.Target) Error!?Move {
        return switch (shift) {
            .batch => |moves| {
                for (moves) |m| {
                    const same = m.t.kind == t.kind and m.t.lane == t.lane and m.t.item == t.item;
                    if (same) return m;
                }
                return null;
            },
            .stretch => |s| {
                // Each call rounds on its own; what they round is
                // `stretchTarget`'s to count, once, where it writes.
                var rounded: u32 = 0;
                const to = stretched(s.x, s.growth, t.at, &rounded);
                const has_dur = t.kind == .section and self.keyText(t.span, "dur") != null;
                const end = stretched(s.x, s.growth, t.at +| t.dur, &rounded);
                return .{ .t = t, .to = to, .dur = if (has_dur) @max(0, end -| to) else null };
            },
            // A retarget moves no form: only the relations that position
            // the landmarks change, and `relationUnder` says how.
            .rewrites => null,
        };
    }

    /// Settle every edge the plan does not set itself: a start or a cue
    /// written on a landmark follows it, a `:dur` end follows its start,
    /// and a relational `:until` follows its own landmark — sweep after
    /// sweep until nothing moves. Bounded: each sweep settles every edge
    /// whose landmark has settled, and a sweep that settles nothing ends
    /// the loop, so every other sweep settles at least one node — two per
    /// section and one per cue.
    fn settle(
        self: *Ctx,
        table: *After,
        sections: []const ?Move,
        cues: []const ?Move,
        shift: Shift,
    ) Error!void {
        const d = self.d;
        var sweeps = 2 * d.sections.len + d.cues.len + 1;
        while (sweeps > 0) : (sweeps -= 1) {
            var moved = false;
            for (d.sections, 0..) |s, i| {
                if (s.at_rel) |at_rel| {
                    const start = &table.start[i];
                    const rel = relationUnder(shift, at_rel);
                    if (sections[i] == null) moved = (try self.follow(start, rel, table)) or moved;
                }
                moved = (try self.settleEnd(i, s, table, sections[i], shift)) or moved;
            }
            for (d.cues, 0..) |c, j| {
                const at_rel = c.at_rel orelse continue;
                const rel = relationUnder(shift, at_rel);
                if (cues[j] == null) moved = (try self.follow(&table.cue[j], rel, table)) or moved;
            }
            if (!moved) return;
        }
    }

    /// One section's end under the plan: the length the plan asks of it,
    /// else its start's (`:dur`), else its landmark's (a relational
    /// `:until`); a literal `:until` is fixed and never moves here. True
    /// when the end moved.
    fn settleEnd(
        self: *Ctx,
        i: usize,
        s: doc.Section,
        table: *After,
        m: ?Move,
        shift: Shift,
    ) Error!bool {
        const end = &table.end[i];
        if (m) |move| {
            if (move.dur) |dur| {
                // A `:until` end is the plan's to set only when the ask changes something.
                const changes = s.until == null or move.to != s.at or dur != s.dur;
                if (changes) return put(end, move.to +| dur);
            }
            if (s.until == null) return put(end, move.to +| s.dur);
        } else if (s.until == null) {
            return put(end, table.start[i] +| s.dur);
        }
        return switch (s.until.?) {
            .literal => false,
            .relation => |rel| try self.follow(end, relationUnder(shift, rel), table),
        };
    }

    /// Put into `slot` the tick `rel` lands on from its landmark as the
    /// table has it; true when that moved. A landing that fails leaves the
    /// slot alone — `refuseStranded` says why before anything is written.
    fn follow(self: *Ctx, slot: *i64, rel: doc.Relation, table: *const After) Error!bool {
        const anchor = table.landmark(self.d, rel) orelse return false;
        return switch (Relations.landFrom(self.map, rel.offset, anchor)) {
            .tick => |tick| put(slot, tick),
            .failed => false,
        };
    }

    // ---- the relations the document holds ----

    /// Every relation the document holds, each with the form it belongs
    /// to (`Held`) — the ONE walk, and the order it answers in: the
    /// landmarks (a section's start, then its end, then the cues), each
    /// lane's content in turn, the placements, and last every formula
    /// lane's origins. `retarget` asks it which relations the selection
    /// reaches, `rename` which name a landmark, `remove` which would
    /// outlive one, and `refuseStranded` — over the same walk — whether
    /// each still lands.
    ///
    /// The timeline's lanes only: a phrase's lanes stay local and carry no
    /// relation (`relation_invalid`), so there is none under them to find.
    /// Arena-owned, like every table a plan is built from.
    fn relations(self: *Ctx) Error![]const Held {
        const d = self.d;
        var out: std.ArrayList(Held) = .empty;
        for (d.sections, 0..) |s, i| {
            const item: u32 = @intCast(i);
            if (s.at_rel) |rel| {
                try self.hold(&out, rel, .{ .section = .{ .item = item, .end = false } });
            }
            if (s.until) |u| if (u == .relation) {
                try self.hold(&out, u.relation, .{ .section = .{ .item = item, .end = true } });
            };
        }
        for (d.cues, 0..) |c, j| {
            if (c.at_rel) |rel| try self.hold(&out, rel, .{ .cue = @intCast(j) });
        }
        for (d.lanes, 0..) |lane, li| {
            try self.holdAll(&out, "note", "notes", lane, @intCast(li));
            try self.holdAll(&out, "keyframe", "keyframes", lane, @intCast(li));
            try self.holdAll(&out, "clip", "clips", lane, @intCast(li));
            try self.holdAll(&out, "event", "events", lane, @intCast(li));
        }
        for (d.places, 0..) |p, i| {
            if (p.at_rel) |rel| try self.hold(&out, rel, .{ .place = @intCast(i) });
        }
        for (d.lanes, 0..) |lane, li| {
            for (lane.origins, 0..) |origin, oi| {
                const item: u32 = @intCast(oi);
                const which: u32 = @intCast(li);
                var owner = Owner{ .origin = .{ .lane = which, .item = item, .until = false } };
                try self.hold(&out, origin.from, owner);
                if (origin.until) |rel| {
                    // The window's end is the same origin, on its other relation.
                    owner.origin.until = true;
                    try self.hold(&out, rel, owner);
                }
            }
        }
        return out.toOwnedSlice(self.arena);
    }

    fn hold(self: *Ctx, out: *std.ArrayList(Held), rel: doc.Relation, owner: Owner) Error!void {
        try out.append(self.arena, .{ .rel = rel, .owner = owner });
    }

    /// Every relation among the `field` children of lane `li` that carry
    /// one (`relations`' content pass, one kind at a time).
    fn holdAll(
        self: *Ctx,
        out: *std.ArrayList(Held),
        comptime tag: []const u8,
        comptime field: []const u8,
        lane: doc.Lane,
        li: u32,
    ) Error!void {
        for (@field(lane, field), 0..) |item, i| {
            const rel = item.at_rel orelse continue;
            try self.hold(out, rel, @unionInit(Owner, tag, .{ .lane = li, .item = @intCast(i) }));
        }
    }

    /// Refuse a plan that would leave a relation landing where the
    /// document could not resolve it: a `(start … -14.5b)` whose landmark
    /// the plan moves across a meter change, or past the ceiling. Only a
    /// relation the plan leaves AS WRITTEN is asked — one whose form it
    /// re-spells is checked when it is written — and only through its
    /// landmark, which is the one thing about it the plan can change.
    ///
    /// A retarget is the case that needs the rule said that way: its
    /// rewrites ARE relations left as written, offset and all, so each is
    /// asked of the landmark it will name instead. And a formula lane's
    /// origins are relations like any other — `(since (start wide 4b))`
    /// is stranded by the same move that strands a keyframe — so every one
    /// of those is asked too: the walk is the whole document's. A plan
    /// already refused is not walked again: one refusal is the answer.
    fn refuseStranded(self: *Ctx, table: *const After, shift: Shift) Error!void {
        if (self.b.summary.refused) return;
        for (try self.relations()) |h| {
            const is_end = h.owner == .section and h.owner.section.end;
            try self.checkKept(
                relationUnder(shift, h.rel),
                table,
                shift,
                heldTarget(self.d, h.owner),
                is_end,
            );
        }
    }

    /// One relation the plan leaves as written — `rel` as the plan leaves
    /// it. A relation the plan REWRITES (`shift`) is asked of the landmark
    /// it will name; any other whose own form moves, or takes a length, is
    /// re-spelled and checked there; and any other again can only newly
    /// fail through its landmark. `t` is the form that carries the
    /// relation, or null for an origin, which no plan re-spells: a formula
    /// lane has no content targets, and its expression is the author's.
    fn checkKept(
        self: *Ctx,
        rel: doc.Relation,
        table: *const After,
        shift: Shift,
        t: ?Select.Target,
        is_end: bool,
    ) Error!void {
        if (self.b.summary.refused) return;
        const rewritten = switch (shift) {
            .rewrites => |list| rewriteOf(list, rel) != null,
            else => false,
        };
        if (!rewritten) {
            if (t) |form| {
                if (try self.shifted(shift, form)) |m| {
                    const respelled = if (is_end) asksLength(m, form) else m.to != form.at;
                    if (respelled) return;
                }
            }
            const now = landmarkNow(self.d, rel) orelse return;
            if (table.landmark(self.d, rel) == now) return;
        }
        const then = table.landmark(self.d, rel) orelse return;
        switch (Relations.landFrom(self.map, rel.offset, then)) {
            .tick => {},
            .failed => |why| try self.refuseLanding(why, rel, loaderToken(rel, why)),
        }
    }

    /// Refuse a plan that would close a section before it opens — its
    /// start moved past an end that stays, or its end followed a landmark
    /// back past its start — with the loader's own code at the `:until`
    /// token, where the loader says it. A section the plan leaves alone is
    /// not its business, however it loaded; a `:dur` end follows its start
    /// and is never the one to reverse.
    fn refuseReversed(self: *Ctx, table: *const After) Error!void {
        for (self.d.sections, 0..) |s, i| {
            const start_moved = table.start[i] != s.at;
            const end_moved = table.end[i] != s.at +| s.dur;
            if (!start_moved and !end_moved) continue;
            if (table.end[i] >= table.start[i]) continue;
            try self.b.refuse(
                .bounds_reversed,
                self.untilSpan(s),
                "section {s} would close at tick {d}, before it opens at tick {d}",
                .{ s.name, table.end[i], table.start[i] },
            );
            return;
        }
    }

    /// Where a `bounds_reversed` on section `i` points: its `:until`
    /// token — a literal's own or a relation's whole form — or the
    /// section's form when a `:dur` closes it.
    fn untilSpan(self: *Ctx, s: doc.Section) Diag.Span {
        const until = s.until orelse return s.span;
        return switch (until) {
            .literal => self.keySpan(s.span, "until") orelse s.span,
            .relation => |rel| rel.span,
        };
    }

    fn revalue(self: *Ctx, x: Op.Revalue) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no :value of its own", .{});
        }
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        const written = value.components(self.gpa, &out, x.value, x.ncomp);
        if (!try self.spelled(written, r.targets[0].span)) return;
        for (r.targets) |t| {
            if (t.kind != .keyframe) continue;
            const w = (try self.where(t.span)) orelse return;
            try self.b.setKeyword(w.site, "value", out.items);
        }
    }

    fn ease(self: *Ctx, x: Op.Ease) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no :ease of its own", .{});
        }
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        if (!try value.source(self.gpa, &out, x.ease)) {
            try self.b.refuse(
                .sjon_diagnostic,
                r.targets[0].span,
                "the easing {s} is not one SJON value",
                .{x.ease},
            );
            return;
        }
        for (r.targets) |t| {
            if (t.kind != .keyframe) continue;
            const w = (try self.where(t.span)) orelse return;
            try self.b.setKeyword(w.site, "ease", out.items);
        }
    }

    /// `resize` moves an END — a note's, a clip's window, a section's
    /// through the closing it was written with — or sets a clip's and a
    /// placement's `:repeat`. A section's end is a landmark, so the plan
    /// is checked against where every edge will sit once it has landed:
    /// an `(end …)` written on the resized section must still land there.
    fn resize(self: *Ctx, x: Op.Resize) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        const dur = x.dur;
        if (dur != null and onlyPlaces(r.targets)) {
            return self.refusePlaces(
                r.targets,
                "has no :dur of its own (its length is its phrase's :length times :repeat; " ++
                    "resize :repeat)",
                .{},
            );
        }

        // A note made longer reaches the next one on its key — one the
        // document holds, or one this same plan is lengthening — and two
        // notes on one key in one lane cannot overlap (the document's
        // own `note_overlap`). A resize is a move that stays put with a
        // duration of its own, which is exactly the batch
        // `refuseOverlaps` was written for, so it is refused there as a
        // move would be rather than written and complained about on
        // reload.
        var ends: std.ArrayList(Move) = .empty;
        defer ends.deinit(self.gpa);
        if (dur) |d| {
            for (r.targets) |t| {
                if (t.kind == .note or t.kind == .section) {
                    try ends.append(self.gpa, .{ .t = t, .to = t.at, .dur = @max(0, d) });
                }
            }
            if (try self.refuseOverlaps(ends.items)) return;
        }

        const table = try self.afterOf(.{ .batch = ends.items });
        if (ends.items.len > 0) {
            try self.refuseStranded(&table, .{ .batch = ends.items });
            try self.refuseReversed(&table);
            if (self.b.summary.refused) return;
        }
        for (r.targets) |t| {
            const w = (try self.where(t.span)) orelse return;
            switch (t.kind) {
                .note => {
                    const d = dur orelse continue;
                    try self.b.setKeyword(w.site, "dur", try self.durationJson(@max(0, d), t.at));
                },
                .section => try self.resizeSection(t, w.site, dur, &table),
                .place => {
                    // A placement's length is its phrase's `:length` times
                    // `:repeat`, so the count is what a resize writes — and
                    // a count it already has is no edit. Writing `:repeat 1`
                    // back keeps the key rather than taking it off.
                    const rep = x.repeat orelse continue;
                    if (rep == self.d.places[t.item].repeat) continue;
                    try self.b.setKeyword(w.site, "repeat", try self.intJson(rep));
                },
                .clip => try self.resizeClip(t, w.site, x),
                // A keyframe and a cue are points: there is no end to
                // move.
                .keyframe, .cue => {},
            }
        }
    }

    /// A clip's `:repeat`, and its own `:length` — its playback window,
    /// which is what `:dur` means for the one form that spells it with
    /// another key.
    fn resizeClip(self: *Ctx, t: Select.Target, site: locate.Site, x: Op.Resize) Error!void {
        if (x.repeat) |rep| try self.b.setKeyword(site, "repeat", try self.intJson(rep));
        const d = x.dur orelse return;
        try self.b.setKeyword(site, "length", try self.durationJson(@max(0, d), t.at));
    }

    /// A section's end put at `at + dur`, through the closing it was
    /// written with (`endWrite`). A `:until` section asked for the length
    /// it already has is left alone: its end did not move, and re-spelling
    /// the author's `12b` as the printer's `12q` is an edit nobody made.
    fn resizeSection(
        self: *Ctx,
        t: Select.Target,
        site: locate.Site,
        dur: ?i64,
        table: *const After,
    ) Error!void {
        const d = dur orelse return;
        const length = @max(0, d);
        const fixed = self.d.sections[t.item].until != null;
        if (fixed and length == t.dur) return;
        const write = (try self.endWrite(t, t.at, length, table)) orelse return;
        try self.b.setKeyword(site, write.key, write.json.?);
    }

    /// An operation about a kind a placement is not, asked over
    /// placements and nothing else: there is nothing here for it, which is
    /// `edit_range_empty` as an empty selection is, and `why` completes
    /// "a placement convenes a phrase and …" with what it lacks. In a
    /// MIXED selection the placements are skipped instead, as a keyframe
    /// is by a `resize` that writes `:dur`.
    fn refusePlaces(
        self: *Ctx,
        selected: []const Select.Target,
        comptime why: []const u8,
        args: anytype,
    ) Error!void {
        try self.b.refuse(
            .edit_range_empty,
            selected[0].span,
            "a placement convenes a phrase and " ++ why ++ "; edit the phrase's own lanes, " ++
                "or select what does",
            args,
        );
    }

    fn velocity(self: *Ctx, x: Op.Velocity) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no :velocity of its own", .{});
        }
        for (r.targets) |t| {
            if (t.kind != .note) continue;
            const w = (try self.where(t.span)) orelse return;
            try self.b.setKeyword(w.site, "vel", try self.intJson(x.vel));
        }
    }

    fn transpose(self: *Ctx, x: Op.Transpose) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no note or clip to transpose", .{});
        }
        var clamped: u32 = 0;
        for (r.targets) |t| {
            const w = (try self.where(t.span)) orelse return;
            switch (t.kind) {
                .note => {
                    const want = @as(i32, t.key orelse 0) + x.semitones;
                    const key = std.math.clamp(want, 0, 127);
                    if (key != want) clamped += 1;
                    try self.b.setKeyword(w.site, "key", try self.intJson(key));
                },
                .clip => {
                    const clip = self.d.lanes[t.lane.?].clips[t.item];
                    const want = @as(i32, clip.transpose) + x.semitones;
                    const semis = std.math.clamp(want, -120, 120);
                    if (semis != want) clamped += 1;
                    try self.b.setKeyword(w.site, "transpose", try self.intJson(semis));
                },
                else => {},
            }
        }
        if (clamped > 0) {
            self.b.summary.inexact = clamped;
            try self.b.note(
                .edit_inexact,
                .warning,
                r.targets[0].span,
                "{d} target(s) clamped to the key range",
                .{clamped},
            );
        }
    }

    // ---- snapping ----

    /// Every selected onset onto the grid, a `strength` of the way.
    ///
    /// `dur-too` moves the END onto the grid as well, and rides along in
    /// the move so it lands whether the onset stays where it is or has
    /// to be re-inserted somewhere else.
    fn quantize(self: *Ctx, x: Op.Quantize) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();

        var moves: std.ArrayList(Move) = .empty;
        defer moves.deinit(self.gpa);
        for (r.targets) |t| {
            const to = ops_quantize.quantized(self.map, t.at, x.grid, x.strength, x.swing);
            var dur: ?i64 = null;
            if (x.dur_too and t.dur > 0) {
                const end = ops_quantize.quantized(
                    self.map,
                    t.at +| t.dur,
                    x.grid,
                    x.strength,
                    x.swing,
                );
                dur = @max(0, end - to);
            }
            try moves.append(self.gpa, .{ .t = t, .to = to, .dur = dur });
        }
        try self.moveAll(moves.items);
    }

    /// By ticks, or by counted steps of a grid.
    fn nudge(self: *Ctx, x: Op.Nudge) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();

        var moves: std.ArrayList(Move) = .empty;
        defer moves.deinit(self.gpa);
        for (r.targets) |t| {
            try moves.append(self.gpa, .{
                .t = t,
                .to = @max(0, ops_quantize.nudged(self.map, t.at, x.delta)),
            });
        }
        try self.moveAll(moves.items);
    }

    // ---- the clip operations ----

    /// Split every selected clip at `at`: the left keeps its bytes and
    /// gains a `:length` up to the split, the right starts there with
    /// `:offset` advanced and the rest of the window.
    ///
    /// Plan 07 spells this as a `replace` by two clips. One of the two IS
    /// the clip that is already there, and a `set_keyword` leaves its
    /// comments and its spelling alone where a rebuild would not, so the
    /// left half is edited in place and only the right half is new — the
    /// same mitigation the risk note asks of `retime`.
    fn split(self: *Ctx, x: Op.Split) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no window to split", .{});
        }

        var made: u32 = 0;
        var lane: ?u32 = null;
        for (r.targets) |t| {
            if (t.kind != .clip) continue;
            // The split has to fall INSIDE the window: on either edge it
            // would make an empty clip, which is not a split.
            if (x.at <= t.at or x.at >= t.at +| t.dur) continue;
            if (lane == null or lane.? != t.lane.?) {
                lane = t.lane.?;
                made = 0;
            }

            const w = (try self.where(t.span)) orelse return;
            const parent = w.parent orelse {
                try self.refuseUnaddressable(t.span);
                return;
            };
            const node = self.nodeOf(t.span) orelse {
                try self.refuseUnaddressable(t.span);
                return;
            };
            const clip = self.d.lanes[t.lane.?].clips[t.item];
            const left = x.at - t.at;

            try self.b.setKeyword(w.site, "length", try self.durationJson(left, t.at));

            var out: value.Buf = .empty;
            defer out.deinit(self.gpa);
            const copied = value.form(self.gpa, &out, self.tree, node, &.{
                .{ .key = "at", .json = try self.positionJson(x.at) },
                .{ .key = "offset", .json = try self.durationJson(clip.offset + left, x.at) },
                .{ .key = "length", .json = try self.durationJson(t.dur - left, x.at) },
            });
            if (!try self.spelled(copied, t.span)) return;
            try self.b.insertPositional(parent, w.slot + 1 + made, out.items);
            made += 1;
        }
        if (made == 0 and !self.b.summary.refused) {
            try self.b.refuse(
                .edit_range_empty,
                r.targets[0].span,
                "no selected clip has {d} inside its window",
                .{x.at},
            );
        }
    }

    /// Merge two adjacent clips of one phrase back into one window.
    ///
    /// The selection has to name exactly that. Anything else is a
    /// selection this operation has nothing to do with, which is
    /// `edit_range_empty` in the same sense an empty one is.
    fn merge(self: *Ctx, x: Op.Merge) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(r.targets, "has no window to merge", .{});
        }

        var left: ?Select.Target = null;
        var right: ?Select.Target = null;
        for (r.targets) |t| {
            if (t.kind != .clip) continue;
            if (left == null) {
                left = t;
            } else if (right == null) {
                right = t;
            }
        }
        const a_t = left orelse {
            try self.b.refuse(
                .edit_range_empty,
                r.targets[0].span,
                "merge wants two clips and the selection named none",
                .{},
            );
            return;
        };
        const b_t = right orelse {
            try self.b.refuse(
                .edit_range_empty,
                a_t.span,
                "merge wants two clips and the selection named one",
                .{},
            );
            return;
        };

        const aw = (try self.where(a_t.span)) orelse return;
        const bw = (try self.where(b_t.span)) orelse return;
        const lane = self.d.lanes[a_t.lane.?];
        const ac = lane.clips[a_t.item];
        const bc = self.d.lanes[b_t.lane.?].clips[b_t.item];

        const adjacent = a_t.lane.? == b_t.lane.? and
            bw.slot == aw.slot + 1 and
            std.mem.eql(u8, ac.phrase, bc.phrase) and
            a_t.at +| a_t.dur == b_t.at;
        if (!adjacent) {
            try self.b.refuse(
                .edit_range_empty,
                b_t.span,
                "these two clips are not adjacent windows of one phrase",
                .{},
            );
            return;
        }

        const parent = bw.parent orelse {
            try self.refuseUnaddressable(b_t.span);
            return;
        };
        try self.b.setKeyword(
            aw.site,
            "length",
            try self.durationJson(b_t.at +| b_t.dur - a_t.at, a_t.at),
        );
        try self.b.removePositional(parent, bw.slot);
    }

    /// Copies of the selection, retimed — inserts and nothing else.
    fn duplicate(self: *Ctx, x: Op.Duplicate) Error!void {
        var r = (try self.targets(x.sel)) orelse return;
        defer r.deinit();
        // A second placement of one phrase gives every target its binds
        // write a second writer, which the loader refuses.
        if (onlyPlaces(r.targets)) {
            return self.refusePlaces(
                r.targets,
                "is not copied: a second placement of one phrase gives each of its binds' " ++
                    "targets a second writer",
                .{},
            );
        }

        // The lane the simulation below is following, and the positions
        // its children will have once every insert has landed: an insert
        // index is a slot in the document the plan PRODUCES.
        var lane: ?u32 = null;
        var sim: std.ArrayList(i64) = .empty;
        defer sim.deinit(self.gpa);
        // A copy is positioned as its original was — on the same landmark,
        // when it was written on one — so its `:at` is measured against the
        // landmarks of the document as it stands.
        const table = try self.afterOf(.{ .rewrites = &.{} });

        for (r.targets) |t| {
            // In a mixed selection the placements are skipped, not copied.
            if (t.kind == .place) continue;
            const to = @max(0, if (x.delta) |delta| t.at +| delta else (x.to orelse t.at));
            const json = (try self.copyJson(t, to, &table)) orelse return;
            const li = t.lane orelse {
                // A section or a cue is a root, and a copy of one goes
                // where a new one would.
                try self.insertRootAfterHead(@tagName(t.kind), json);
                continue;
            };
            if (lane == null or lane.? != li) {
                lane = li;
                sim.clearRetainingCapacity();
                const kids = (try self.children(li)) orelse return;
                for (kids) |kid| try sim.append(self.gpa, kid.at);
            }
            const w = (try self.where(t.span)) orelse return;
            const parent = w.parent orelse {
                try self.refuseUnaddressable(t.span);
                return;
            };
            const index = slotAmong(sim.items, to);
            try sim.insert(self.gpa, index, to);
            try self.b.insertPositional(parent, index, json);
        }
    }

    /// The copy of `t` landing at `to`, as JSON: the form as the author
    /// wrote it, its `:at` re-spelled and every duration whose spelling
    /// has to follow the new anchor. Null after a refusal — a copy is a
    /// NEW note, so it overlaps its own original too, and nothing is
    /// ignored in that check. Arena-owned.
    ///
    /// The `:at` is the relation the position was WRITTEN as when it was
    /// one — the SAME landmark, with the offset that is the copy's
    /// displacement (`atJson`, a move's rule) — and a literal only when
    /// the original's was. A copy flattened to a literal would be left
    /// behind by the landmark's next move while everything around it
    /// followed; and a copy whose offset cannot land is refused here as a
    /// move's would be. `table` is the landmark table of the document as
    /// it stands.
    fn copyJson(self: *Ctx, t: Select.Target, to: i64, table: *const After) Error!?[]const u8 {
        if (t.kind == .note) {
            if (self.overlapping(t.lane.?, t.key.?, to, t.dur, null)) |span| {
                try self.b.refuse(
                    .edit_overlap,
                    span,
                    "the copy at {d} would sound over a note on key {d}",
                    .{ to, t.key.? },
                );
                return null;
            }
        }
        const node = self.nodeOf(t.span) orelse {
            try self.refuseUnaddressable(t.span);
            return null;
        };
        var overrides: std.ArrayList(value.Override) = .empty;
        defer overrides.deinit(self.gpa);
        // Null when the relation already lands there — a copy of a form
        // onto its own position, which needs no `:at` of its own.
        if (try self.atJson(t, to, table)) |at| {
            try overrides.append(self.gpa, .{ .key = "at", .json = at });
        }
        for (duration_keys) |key| {
            if (try self.driftJson(t, key, to)) |json| {
                try overrides.append(self.gpa, .{ .key = key, .json = json });
            }
        }
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        const copied = value.form(self.gpa, &out, self.tree, node, overrides.items);
        if (!try self.spelled(copied, t.span)) return null;
        return try self.arena.dupe(u8, out.items);
    }

    // ---- the range operations ----

    /// Scale `[from, to)` by `p/q` and shift what follows by the growth.
    ///
    /// One mapping does all of it: a tick before the range stays, a tick
    /// inside it scales from the range's start, and a tick after it moves
    /// by the range's growth. Every `:at` goes through that mapping and
    /// every `:dur` is the distance between its form's two mapped ends,
    /// so a note inside the range is scaled, a note that merely REACHES
    /// into it is stretched by what happened inside, and a note after it
    /// only moves.
    ///
    /// The mapping is strictly increasing, so nothing overtakes a
    /// neighbour and every action is a `set_keyword`. A position that
    /// leaves the integer grid is rounded (half to even, so a scaled
    /// document does not drift one way) and counted in `edit_inexact`.
    fn stretch(self: *Ctx, x: Op.Stretch) Error!void {
        const growth = (try self.stretchGrowth(x)) orelse return;

        var r = try Select.resolve(self.gpa, self.d, .{});
        defer r.deinit();
        if (r.targets.len == 0) {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "the document holds nothing to stretch",
                .{},
            );
            return;
        }
        self.b.summary.targets = @intCast(r.targets.len);

        var inexact: u32 = 0;
        const shift: Shift = .{ .stretch = .{ .x = x, .growth = growth.ticks } };
        const table = try self.afterOf(shift);
        for (r.targets) |t| {
            if (!try self.stretchTarget(x, growth.ticks, t, &inexact, &table)) return;
        }
        // A section dragged past its own `:until`, or an `(end …)` the
        // mapping pushes off the grid: refused as a retime's would be.
        try self.refuseReversed(&table);
        try self.refuseStranded(&table, shift);

        if (inexact > 0 or growth.rounded) {
            self.b.summary.inexact = inexact;
            try self.b.note(
                .edit_inexact,
                .warning,
                .{ .start = 0, .end = 0 },
                "{d} position(s) rounded onto the grid by {d}/{d}{s}",
                .{
                    inexact,
                    x.p,
                    x.q,
                    if (growth.rounded) "; the range's own growth rounded too" else "",
                },
            );
        }
    }

    /// How far what follows the range moves, and whether that rounded.
    const Growth = struct { ticks: i64, rounded: bool };

    /// The range's growth under `p/q`, or null after a refusal: an
    /// empty range or a zero ratio is nothing to do, and a range that
    /// scales past the grid ceiling is `tick_overflow` HERE — before an
    /// action is written — rather than every position saturating onto
    /// one tick (plan 03: a diagnostic, never a wrap). The growth is not
    /// a POSITION: it is how far what follows moves, and rounding it is
    /// one fact about the stretch rather than one document position that
    /// landed off the grid, so it is reported apart from the count.
    fn stretchGrowth(self: *Ctx, x: Op.Stretch) Error!?Growth {
        if (x.p == 0 or x.q == 0 or x.to <= x.from) {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "a stretch wants a non-empty range and a non-zero ratio",
                .{},
            );
            return null;
        }
        var rounded: u32 = 0;
        const span = x.to -| x.from;
        const grown = scaleTicks(span, x.p, x.q, &rounded);
        if (grown > Grid.MAX_TICK) {
            try self.b.refuse(
                .tick_overflow,
                .{ .start = 0, .end = 0 },
                "{d} ticks scaled by {d}/{d} is past the grid ceiling ({d})",
                .{ span, x.p, x.q, Grid.MAX_TICK },
            );
            return null;
        }
        return .{ .ticks = grown -| span, .rounded = rounded > 0 };
    }

    /// One target under the stretch: its `:at` through the mapping — a
    /// relation's offset when the position was written on a landmark — and
    /// its duration as the distance between its two mapped ends, each
    /// written only when it changes — or re-spelled when only its anchor
    /// moved (`1bar` from a bar line is not `1bar` from a quarter note
    /// later). False after a refusal: the growth alone can push the tail
    /// off the grid even where the range itself scaled cleanly.
    fn stretchTarget(
        self: *Ctx,
        x: Op.Stretch,
        growth: i64,
        t: Select.Target,
        inexact: *u32,
        table: *const After,
    ) Error!bool {
        const to = stretched(x, growth, t.at, inexact);
        if (to > Grid.MAX_TICK or to < 0) {
            try self.b.refuse(
                .tick_overflow,
                t.span,
                "this stretch would put a position at tick {d}, past the grid ceiling ({d})",
                .{ to, Grid.MAX_TICK },
            );
            return false;
        }
        const w = (try self.where(t.span)) orelse return false;
        if (to != t.at) {
            // A position written on a landmark keeps the landmark: the
            // mapping moves its offset, as a retime's would.
            const at = try self.atJson(t, to, table);
            if (at == null and self.b.summary.refused) return false;
            if (at) |json| try self.b.setKeyword(w.site, "at", json);
        }

        const key: []const u8 = switch (t.kind) {
            .note, .section => "dur",
            // A window the document does not spell is the phrase's
            // length times `:repeat`, and writing it out would fix a
            // number the document deliberately left to the phrase — a
            // placement's the same, so the mapping scales neither.
            .clip => "length",
            .keyframe, .cue, .place => return true,
        };
        if (self.keyText(t.span, key) == null) return true;
        const dur = stretched(x, growth, t.at +| t.dur, inexact) - to;
        if (dur == t.dur) {
            if (try self.driftJson(t, key, to)) |json| try self.b.setKeyword(w.site, key, json);
            return true;
        }
        try self.b.setKeyword(w.site, key, try self.durationJson(@max(0, dur), to));
        return true;
    }

    // ---- the map operations ----

    /// Refuse a map edit on a CONDUCTED document. True = refused.
    ///
    /// Plan 03: "one owner of time per document". A `:conductor` hands
    /// that ownership to the anchor, and a document that carries its own
    /// `(tempo-point …)` beside one is `conductor_conflict` the moment it
    /// is read — by the loader (`fromSjon`) and by the derivation
    /// (`time/derive.conduct`) alike. So the planner that INSERTS one was
    /// planning a document that will not load: the plan came back as an
    /// `insert_root`, the splice succeeded, and the reload the edit ends
    /// with raised `conductor_conflict` on text the author never asked
    /// for. Plan 07's contract is that a refused plan is diagnostics and
    /// an accepted one is applicable, so this is a refusal with the code
    /// the reload would have raised, named at the anchor that owns the
    /// time (the final review's I3).
    ///
    /// `tempura inline` and `materialize` are not the way out either:
    /// what moves the ownership back to the document is taking the
    /// `:conductor` off the `(timeline …)`, which is an edit to make
    /// deliberately and not a side effect of inserting a point.
    fn refuseIfConducted(self: *Ctx, what: []const u8) Error!bool {
        const id = self.d.conductor orelse return false;
        try self.b.refuse(
            .conductor_conflict,
            if (self.d.anchorById(id)) |anchor| anchor.span else .{ .start = 0, .end = 0 },
            "this document names the :conductor '{s}', which owns its time: a {s} point of its " ++
                "own would not load (one owner of time per document). Take the :conductor off " ++
                "the (timeline …) first",
            .{ id, what },
        );
        return true;
    }

    /// A point at a tick the map already has a point at: the reload
    /// would say `tempo_map_invalid` / `meter_map_invalid` ("not after
    /// the previous point"), so the planner says it first, with that
    /// code, at the point that is there. True = refused.
    fn refuseIfOccupied(
        self: *Ctx,
        code: Diag.Code,
        what: []const u8,
        points: anytype,
        tick: i64,
    ) Error!bool {
        for (points) |p| {
            if (p.tick != tick) continue;
            try self.b.refuse(
                code,
                p.span,
                "a {s} point already sits at tick {d}; a second one there would not load (one " ++
                    "point per tick). Remove this one first, or insert at another tick",
                .{ what, tick },
            );
            return true;
        }
        return false;
    }

    /// A tempo point, and — in `wall_clock` mode — the retime that keeps
    /// every later event at the second it was already at.
    fn insertTempo(self: *Ctx, x: Op.InsertTempo) Error!void {
        if (try self.refuseIfConducted("tempo")) return;
        const point = asWritten(x.point);
        if (!TimeMap.tempoOk(point)) {
            try self.b.refuse(
                .tempo_map_invalid,
                self.lastSpan(.tempo),
                "this tempo is no tempo the map honours (microseconds per quarter note, finite " ++
                    "and above zero), so the document would not load",
                .{},
            );
            return;
        }
        // The map honours any positive tempo; the MANIFEST does not, and
        // its refusal is the reload's `sjon_diagnostic` — so it is this
        // plan's too, rather than a document that validates with errors.
        if (!doc.tempoInManifest(point)) {
            const b = doc.tempo_bounds;
            try self.b.refuse(
                .sjon_diagnostic,
                self.lastSpan(.tempo),
                "a tempo point's :qpm is {d}..{d} and its :us {d}..{d} (the manifest's " ++
                    "qpm-value and us-per-quarter), so the document would not load",
                .{ b.qpm_min, b.qpm_max, b.us_min, b.us_max },
            );
            return;
        }
        if (try self.refuseIfOccupied(
            .tempo_map_invalid,
            "tempo",
            self.d.tempo,
            x.point.tick,
        )) return;
        if (x.mode == .wall_clock) try self.keepSeconds(x.point);

        var f = try value.Form.init(self.gpa, "tempo-point");
        defer f.deinit();
        // A tempo point's `:at` is a `grid-position`: frame-free, or
        // the text this edit writes does not reload.
        try f.positionGrid("at", self.map, x.point.tick);
        const written = switch (x.point.tempo) {
            .us => |us| f.integer("us", us),
            .qpm => |qpm| f.float("qpm", @floatCast(qpm)),
        };
        if (!try self.spelled(written, .{ .start = 0, .end = 0 })) return;
        try self.insertRootInOrder("tempo-point", x.point.tick, self.d.tempo, try f.done());
    }

    /// `wall_clock`'s half of `insertTempo`: every event after `point`
    /// retimed to the SECOND it is at now, under the map `point` makes —
    /// lossy by construction, and every rounding counted and said.
    fn keepSeconds(self: *Ctx, point: doc.TempoPoint) Error!void {
        var points: std.ArrayList(doc.TempoPoint) = .empty;
        defer points.deinit(self.gpa);
        try points.appendSlice(self.gpa, self.d.tempo);
        var at: usize = points.items.len;
        for (points.items, 0..) |p, i| {
            if (p.tick > point.tick) {
                at = i;
                break;
            }
        }
        try points.insert(self.gpa, at, point);
        var after = try TimeMap.derive(
            self.gpa,
            points.items,
            self.d.meter,
            self.map.length,
            self.d.end,
            self.d.frames(),
        );
        defer after.deinit();

        // `point.tick` is on the grid (`Op.offGrid`), so one past it is.
        var moved = try Select.resolve(self.gpa, self.d, .{
            .range = .{ point.tick + 1, Grid.MAX_TICK },
        });
        defer moved.deinit();
        self.b.summary.targets = @intCast(moved.targets.len);

        const found = try wallClockMoves(self.gpa, self.map, &after.map, moved.targets);
        defer self.gpa.free(found.moves);
        try self.moveAll(found.moves);
        if (found.inexact == 0) return;
        self.b.summary.inexact = found.inexact;
        try self.b.note(
            .edit_inexact,
            .warning,
            .{ .start = 0, .end = 0 },
            "{d} wall-clock position(s) rounded onto the grid",
            .{found.inexact},
        );
    }

    /// A meter point, and the re-spelling that keeps the document saying
    /// what it said.
    ///
    /// A `bar` or a `b` literal after the change means a different tick
    /// the moment the bars change length, so every literal whose MEANING
    /// would move is written out again from the tick it meant — under the
    /// new map, in the same plan. A `q`, a `t` and an `s` stand: they name
    /// the grid and the clock, neither of which a meter touches.
    fn insertMeter(self: *Ctx, x: Op.InsertMeter) Error!void {
        if (try self.refuseIfConducted("meter")) return;
        if (!TimeMap.meterOk(x.point)) {
            try self.b.refuse(
                .meter_map_invalid,
                self.lastSpan(.meter),
                "[{d} {d}] is not a meter the map honours (n is 1..64 and d one of 1, 2, 4, 8, " ++
                    "16, 32), so the document would not load",
                .{ x.point.n, x.point.d },
            );
            return;
        }
        if (try self.refuseIfOccupied(
            .meter_map_invalid,
            "meter",
            self.d.meter,
            x.point.tick,
        )) return;
        if (self.map.isBarLine(x.point.tick) == null) {
            try self.b.refuse(
                .edit_off_bar,
                self.lastSpan(.meter),
                "a meter point sits on a bar line of the meter before it; tick {d} does not",
                .{x.point.tick},
            );
            return;
        }

        var points: std.ArrayList(doc.MeterPoint) = .empty;
        defer points.deinit(self.gpa);
        try points.appendSlice(self.gpa, self.d.meter);
        var at: usize = points.items.len;
        for (points.items, 0..) |p, i| {
            if (p.tick > x.point.tick) {
                at = i;
                break;
            }
        }
        try points.insert(self.gpa, at, x.point);

        var after = try TimeMap.derive(
            self.gpa,
            self.d.tempo,
            points.items,
            self.map.length,
            self.d.end,
            self.d.frames(),
        );
        defer after.deinit();

        for (self.tree.root) |root| {
            if (self.tree.tagOf(root) != .form) continue;
            try self.respellUnder(&after.map, root);
        }

        var f = try value.Form.init(self.gpa, "meter-point");
        defer f.deinit();
        // The meter twin of the tempo insert above: a `grid-position`
        // `:at`, spelled frame-free whatever the document wrote.
        try f.positionGrid("at", self.map, x.point.tick);
        try f.raw(
            "sig",
            try std.fmt.allocPrint(self.arena, "[{d},{d}]", .{ x.point.n, x.point.d }),
        );
        try self.insertRootInOrder("meter-point", x.point.tick, self.d.meter, try f.done());
    }

    /// Re-spell every position and duration of `node` (and of its
    /// children) that `after` would read as a different tick. A tempo
    /// or meter point's own `:at` is re-spelled frame-free
    /// (`isMapPoint`, `value.positionGrid`): `grid-position` refuses
    /// `f`, so a frames document must survive its own meter edits.
    fn respellUnder(
        self: *Ctx,
        after: *const TimeMap.TimeMap,
        node: sjon.Ast.NodeIndex,
    ) Error!void {
        const hdr = self.tree.formHeader(node);
        const span: Diag.Span = .{
            .start = self.tree.spanOf(node).start,
            .end = self.tree.spanOf(node).end,
        };

        // The anchor every duration on this form is measured from.
        var anchor: i64 = 0;
        if (self.literalOf(node, "at")) |lit| {
            anchor = switch (self.map.tickFromLiteral(lit) catch return) {
                // An inexact landing is its tick — the floored one stands.
                .tick, .inexact => |t| t,
                .err => 0,
            };
        }

        if (self.literalOf(node, "at")) |lit| {
            const now = switch (after.tickFromLiteral(lit) catch return) {
                .tick, .inexact => |t| t,
                .err => anchor,
            };
            if (now != anchor) {
                const w = (try self.where(span)) orelse return;
                var out: value.Buf = .empty;
                defer out.deinit(self.gpa);
                // The one head pair whose `:at` is a `grid-position`: a
                // tempo or meter point refuses `f` as it refuses `s`, so
                // its respelling is frame-free (`TimeMap.spellGrid`) —
                // a frames document must survive its own meter edits.
                if (isMapPoint(hdr.head)) {
                    try value.positionGrid(self.gpa, &out, after, anchor);
                } else {
                    try value.position(self.gpa, &out, after, anchor);
                }
                try self.b.setKeyword(w.site, "at", out.items);
            }
        }
        for (duration_keys) |key| {
            const lit = self.literalOf(node, key) orelse continue;
            const was = switch (self.map.durationTicks(lit, anchor) catch continue) {
                // An `f` duration never moves under a METER edit — its
                // tick comes from the tempo map's seam alone — so the
                // `was == now` test below leaves it exactly where it was.
                .tick, .inexact => |t| t,
                .err => continue,
            };
            const now = switch (after.durationTicks(lit, anchor) catch continue) {
                .tick, .inexact => |t| t,
                .err => continue,
            };
            if (was == now) continue;
            const w = (try self.where(span)) orelse return;
            var out: value.Buf = .empty;
            defer out.deinit(self.gpa);
            try value.duration(self.gpa, &out, after, was, anchor);
            try self.b.setKeyword(w.site, key, out.items);
        }

        for (hdr.children) |child| {
            if (self.tree.tagOf(child) != .form) continue;
            try self.respellUnder(after, child);
        }
    }

    /// `key`'s value on `node` as a position literal, or null when the
    /// form has no such key or it is not a number with a unit.
    fn literalOf(self: *Ctx, node: sjon.Ast.NodeIndex, key: []const u8) ?Pos.Literal {
        for (self.tree.formHeader(node).children) |child| {
            if (self.tree.tagOf(child) != .kvpair) continue;
            const kv = self.tree.kvpairHeader(child);
            if (!std.mem.eql(u8, kv.key, key)) continue;
            if (self.tree.tagOf(kv.value) != .number_with_unit) return null;
            const s = self.tree.spanOf(kv.value);
            return switch (Pos.parse(self.tree.source[s.start..s.end])) {
                .ok => |lit| lit,
                .err => null,
            };
        }
        return null;
    }

    /// Where to point a refusal about the tempo or meter map: its last
    /// point, or the start of the document.
    fn lastSpan(self: *Ctx, which: enum { tempo, meter }) Diag.Span {
        return switch (which) {
            .tempo => if (self.d.tempo.len > 0) self.d.tempo[self.d.tempo.len - 1].span else .{
                .start = 0,
                .end = 0,
            },
            .meter => if (self.d.meter.len > 0) self.d.meter[self.d.meter.len - 1].span else .{
                .start = 0,
                .end = 0,
            },
        };
    }

    // ---- names ----

    /// One in-place edit a rename or a retarget wants, before they are put
    /// in document order: `set_keyword` of `key` on the form at `site` —
    /// or, for a null `key`, a `replace` of the landmark TOKEN at `site`
    /// (`tokenSwaps`).
    const Write = struct { site: locate.Site, key: ?[]const u8, json: []const u8 };

    /// A name, on the form that owns it and on every cross-reference to it
    /// — a landmark's relations included, each a `replace` of its
    /// landmark token wherever the author wrote it (`tokenSwaps`). A name
    /// another form already holds is refused first (`refuseNameTaken`).
    fn rename(self: *Ctx, x: Op.Rename) Error!void {
        if (try self.refuseNameTaken(x)) return;
        var writes: std.ArrayList(Write) = .empty;
        const to = try self.symbolJson(x.to);
        const collected = switch (x.what) {
            .lane => try self.renameLane(&writes, x.from, to),
            .section => try self.renameDeclared(&writes, false, x.from, to),
            .cue => try self.renameDeclared(&writes, true, x.from, to),
            .phrase => try self.renamePhrase(&writes, x.from, to),
            .target => try self.renameTarget(&writes, x.from, to),
            .anchor => try self.renameAnchor(&writes, x.from, to),
        };
        if (!collected) return;

        if (writes.items.len == 0) {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "nothing in this document is a {s} named {s}",
                .{ @tagName(x.what), x.from },
            );
            return;
        }
        // Document order: a rename touches forms all over a document and
        // the order it touches them in is the document's own.
        std.sort.insertion(Write, writes.items, {}, byDocumentOrder);
        for (writes.items) |w| {
            if (w.key) |key| {
                try self.b.setKeyword(w.site, key, w.json);
            } else {
                try self.b.replace(w.site, w.json);
            }
        }
    }

    /// One `set_keyword` on the form whose span is `span`. False after a
    /// refusal.
    fn writeKey(
        self: *Ctx,
        out: *std.ArrayList(Write),
        span: Diag.Span,
        key: []const u8,
        json: []const u8,
    ) Error!bool {
        const w = (try self.where(span)) orelse return false;
        try out.append(self.arena, .{ .site = w.site, .key = key, .json = json });
        return true;
    }

    /// The `:name` of every section called `from` — or the `:id` of every
    /// cue, which is what an `(at-cue …)` lands on — and the landmark
    /// token of every relation naming it, wherever the author wrote it: a
    /// section's `:until`, a keyframe's `:at`, a formula lane's `:expr`. A
    /// cue's display `:name` is prose and is not touched, and a cue with
    /// no `:id` is no landmark to name. False after a refusal.
    fn renameDeclared(
        self: *Ctx,
        writes: *std.ArrayList(Write),
        comptime cue: bool,
        from: []const u8,
        to: []const u8,
    ) Error!bool {
        const forms = if (cue) self.d.cues else self.d.sections;
        for (forms) |form| {
            const name = if (cue) (form.id orelse continue) else form.name;
            if (!std.mem.eql(u8, name, from)) continue;
            if (!try self.writeKey(writes, form.span, if (cue) "id" else "name", to)) return false;
        }
        const named = try self.naming(try self.relations(), cue, from);
        return self.tokenSwaps(writes, named, to);
    }

    /// Every relation in the document naming `name` — a cue's `:id` when
    /// `cue`, else a section's `:name` on either of its two edges.
    /// Arena-owned.
    fn naming(
        self: *Ctx,
        held: []const Held,
        cue: bool,
        name: []const u8,
    ) Error![]const doc.Relation {
        var out: std.ArrayList(doc.Relation) = .empty;
        for (held) |h| {
            if (h.rel.edge.namesCue() != cue) continue;
            if (!std.mem.eql(u8, h.rel.target, name)) continue;
            try out.append(self.arena, h.rel);
        }
        return out.toOwnedSlice(self.arena);
    }

    /// The landmark token of each relation in `rels` replaced by `json`:
    /// one `replace` at the token's own address, so the relation keeps its
    /// layout, the expression around an origin keeps every byte, and a
    /// comment inside it survives. `rels` is the document's own relations
    /// or the ones a retarget re-points — the one write a `retarget` and a
    /// landmark's `rename` make. False after a refusal.
    fn tokenSwaps(
        self: *Ctx,
        out: *std.ArrayList(Write),
        rels: anytype,
        json: []const u8,
    ) Error!bool {
        for (rels) |r| {
            const rel = if (@TypeOf(r) == Rewrite) r.rel else r;
            const site = (try self.siteOf(rel.target_span)) orelse {
                try self.refuseUnaddressable(rel.target_span);
                return false;
            };
            try out.append(self.arena, .{ .site = site, .key = null, .json = json });
        }
        return true;
    }

    /// A name another form already holds is not this rename's to give.
    /// Asked only where the loader makes a name unique: a section's
    /// `:name` and a cue's `:id` — the landmark every relation of its edge
    /// resolves to (`duplicate_cross_ref_target`) — a timeline lane's
    /// `:name` (`lane_duplicate`), one phrase's lanes among themselves,
    /// which its binds resolve by, a phrase's `:name` and an anchor's
    /// `:id` (cross-ref targets), and a section against a pass-through
    /// scene (`scene_duplicate`). A lane's `:target` is not unique — two
    /// lanes may drive one — and is not asked.
    ///
    /// Renaming a form to the name it holds is the no-op it always was.
    /// Refused at the form that holds the taken name. True once refused.
    fn refuseNameTaken(self: *Ctx, x: Op.Rename) Error!bool {
        if (std.mem.eql(u8, x.from, x.to)) return false;
        const d = self.d;
        switch (x.what) {
            .section => {
                if (sectionNamed(d, x.to)) |i| {
                    return self.nameTaken(d.sections[i].span, section_taken, .{x.to});
                }
                for (d.passthrough) |p| {
                    if (!std.mem.eql(u8, p.head, "scene")) continue;
                    const scene = doc.checks.sceneName(p.text) orelse continue;
                    if (std.mem.eql(u8, scene, x.to)) {
                        return self.nameTaken(p.span, scene_taken, .{x.to});
                    }
                }
            },
            .cue => if (cueWithId(d, x.to)) |j| {
                return self.nameTaken(d.cues[j].span, cue_taken, .{x.to});
            },
            .lane => {
                if (self.laneByName(x.to)) |li| {
                    return self.nameTaken(d.lanes[li].span, lane_taken, .{x.to});
                }
                for (d.phrases) |p| {
                    const inner = phraseLane(p, x.to) orelse continue;
                    if (phraseLane(p, x.from) == null) continue;
                    return self.nameTaken(inner.span, phrase_lane_taken, .{ p.name, x.to });
                }
            },
            .phrase => if (d.phraseByName(x.to)) |p| {
                return self.nameTaken(p.span, phrase_taken, .{x.to});
            },
            .anchor => if (d.anchorById(x.to)) |a| {
                return self.nameTaken(a.span, anchor_taken, .{x.to});
            },
            .target => {},
        }
        return false;
    }

    /// `edit_name_taken` at `span`, saying `why` about the taken name.
    fn nameTaken(self: *Ctx, span: Diag.Span, comptime why: []const u8, args: anytype) Error!bool {
        try self.b.refuse(.edit_name_taken, span, why, args);
        return true;
    }

    /// The writes a lane rename comes to: the `:name` of every lane called
    /// `from` — the timeline's, and a phrase's, which the `(bind :lane …)`
    /// of a placement placing that phrase resolves by — and the `:lane` of
    /// every bind naming it. A clip places the phrase's lane of the SAME
    /// name, so a name is one lane everywhere it is declared. False after
    /// a refusal.
    fn renameLane(
        self: *Ctx,
        writes: *std.ArrayList(Write),
        from: []const u8,
        to: []const u8,
    ) Error!bool {
        for (self.d.lanes) |lane| {
            if (!std.mem.eql(u8, lane.name, from)) continue;
            if (!try self.writeKey(writes, lane.span, "name", to)) return false;
        }
        for (self.d.phrases) |phrase| {
            const inner = phraseLane(phrase, from) orelse continue;
            if (!try self.writeKey(writes, inner.span, "name", to)) return false;
        }
        for (self.d.places) |place| {
            for (place.binds) |one| {
                if (!std.mem.eql(u8, one.lane, from)) continue;
                if (!try self.writeKey(writes, one.span, "lane", to)) return false;
            }
        }
        return true;
    }

    /// The phrase's `:name`, the `:phrase` of every clip that plays it and
    /// of every placement that convenes it. False after a refusal.
    fn renamePhrase(
        self: *Ctx,
        writes: *std.ArrayList(Write),
        from: []const u8,
        to: []const u8,
    ) Error!bool {
        for (self.d.phrases) |p| {
            if (!std.mem.eql(u8, p.name, from)) continue;
            if (!try self.writeKey(writes, p.span, "name", to)) return false;
        }
        for (self.d.lanes) |lane| {
            for (lane.clips) |clip| {
                if (!std.mem.eql(u8, clip.phrase, from)) continue;
                if (!try self.writeKey(writes, clip.span, "phrase", to)) return false;
            }
        }
        for (self.d.places) |place| {
            if (!std.mem.eql(u8, place.phrase, from)) continue;
            if (!try self.writeKey(writes, place.span, "phrase", to)) return false;
        }
        return true;
    }

    /// The `:target` of every lane that names `from`, and of every bind
    /// that sends a phrase lane to it. A pacer form that declares this
    /// name is not ours to edit, and renaming only our half would break
    /// the pair: refused, false.
    fn renameTarget(
        self: *Ctx,
        writes: *std.ArrayList(Write),
        from: []const u8,
        to: []const u8,
    ) Error!bool {
        for (self.d.passthrough) |pt| {
            if (!self.passthroughNames(pt, from)) continue;
            try self.b.refuse(
                .edit_readonly_passthrough,
                pt.span,
                "({s} …) passes through to pacer and names {s}; rename it there",
                .{ pt.head, from },
            );
            return false;
        }
        for (self.d.lanes) |lane| {
            if (!std.mem.eql(u8, lane.target, from)) continue;
            if (!try self.writeKey(writes, lane.span, "target", to)) return false;
        }
        for (self.d.places) |place| {
            for (place.binds) |one| {
                if (!std.mem.eql(u8, one.target, from)) continue;
                if (!try self.writeKey(writes, one.span, "target", to)) return false;
            }
        }
        return true;
    }

    /// The anchor's `:id`, the `(timeline …)`'s `:conductor` when it
    /// names it, and the `:from` of every lane bound to it. False after a
    /// refusal.
    fn renameAnchor(
        self: *Ctx,
        writes: *std.ArrayList(Write),
        from: []const u8,
        to: []const u8,
    ) Error!bool {
        for (self.d.anchors) |anchor| {
            if (!std.mem.eql(u8, anchor.id, from)) continue;
            if (!try self.writeKey(writes, anchor.span, "id", to)) return false;
        }
        if (self.d.conductor) |cond| {
            if (std.mem.eql(u8, cond, from)) {
                if (self.timelineSite()) |site| {
                    const write: Write = .{ .site = site, .key = "conductor", .json = to };
                    try writes.append(self.arena, write);
                }
            }
        }
        for (self.d.lanes) |lane| {
            const binding = lane.binding orelse continue;
            if (!std.mem.eql(u8, binding.anchor, from)) continue;
            if (!try self.writeKey(writes, lane.span, "from", to)) return false;
        }
        return true;
    }

    /// Whether a pass-through pacer form declares `name` — as its
    /// `:name`, its `:id` or its `:target`.
    fn passthroughNames(self: *Ctx, pt: doc.Passthrough, name: []const u8) bool {
        const node = self.nodeOf(pt.span) orelse return false;
        if (self.tree.tagOf(node) != .form) return false;
        for (self.tree.formHeader(node).children) |child| {
            if (self.tree.tagOf(child) != .kvpair) continue;
            const kv = self.tree.kvpairHeader(child);
            const is_name = std.mem.eql(u8, kv.key, "name") or
                std.mem.eql(u8, kv.key, "id") or
                std.mem.eql(u8, kv.key, "target");
            if (!is_name) continue;
            if (self.tree.tagOf(kv.value) != .symbol) continue;
            if (std.mem.eql(u8, self.tree.symbolText(kv.value), name)) return true;
        }
        return false;
    }

    /// The `(timeline …)` root's address — the document's first root, by
    /// plan 02's "once, first".
    fn timelineSite(self: *Ctx) ?locate.Site {
        for (self.tree.root, 0..) |root, i| {
            if (self.tree.tagOf(root) != .form) continue;
            if (!std.mem.eql(u8, self.tree.formHeader(root).head, "timeline")) continue;
            return .{ .root = @intCast(i), .path = &.{} };
        }
        return null;
    }

    // ---- declarations moved ----

    /// `reorder`: move a `(section …)` declaration to another place among
    /// the document's roots — directly after, or directly before, the
    /// section named.
    ///
    /// One plan, the two actions a move is: `remove_root` at the index the
    /// root holds now, and `insert_root` of the root's own value at the
    /// slot the removal leaves for it (`apply` runs the removals before
    /// the inserts, so an insert's index is a slot in the list the removal
    /// leaves behind). Nothing about the document's resolution depends on
    /// where a declaration stands — a relation may name a landmark
    /// declared later — so every position is exactly what it was; the
    /// order is the one the author reads, and the one the exporter prints
    /// the scenes in.
    ///
    /// Already in that place is `edit_range_empty`, and a name no section
    /// holds is said as a rename says it. The layout is the two actions'
    /// own: the run that led the root — its newlines, the blank line —
    /// goes with the removal, and the root takes the run that led the one
    /// it now stands in front of. The root travels as its VALUE, which
    /// carries no comments (`value.node`), so a comment inside it, or in
    /// the run that led it, is lost — and said: `edit_trivia_lost`, a
    /// warning, the move going through. The same warning says the other
    /// side of that splice: a comment leading the root the moved one lands
    /// in front of comes to introduce the moved declaration
    /// (`landsUnderComment`).
    fn reorder(self: *Ctx, x: Op.Reorder) Error!void {
        const d = self.d;
        const moved = sectionNamed(d, x.name) orelse return self.refuseNoSection(x.name);
        const span = d.sections[moved].span;
        if (x.after == null and x.before == null) {
            try self.b.refuse(
                .edit_range_empty,
                span,
                "a section moves directly after or before another one; neither was named",
                .{},
            );
            return;
        }
        const other = x.after orelse x.before.?;
        const pivot = sectionNamed(d, other) orelse return self.refuseNoSection(other);
        const old = (try self.where(span)) orelse return;
        const at = (try self.where(d.sections[pivot].span)) orelse return;
        // A section is a root, so its slot is its index among the roots.
        if (old.parent != null or at.parent != null) return self.refuseUnaddressable(span);

        // Counted in `i64`: the slot below the first root is `0 - 1`.
        const o: i64 = old.slot;
        const p: i64 = at.slot;
        const before = x.before != null;
        // It already follows the pivot, or already precedes it — or IS it.
        const there = if (before) p == o + 1 or p == o else p == o - 1 or p == o;
        if (there) {
            try self.b.refuse(.edit_range_empty, span, "it is already there", .{});
            return;
        }
        // Where the pivot stands once the moved root is gone, then the
        // slot after it or before it.
        const kept = if (p > o) p - 1 else p;
        const slot: i64 = if (before) kept else kept + 1;

        const node = self.nodeOf(span) orelse return self.refuseUnaddressable(span);
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        const copied = value.node(self.gpa, &out, self.tree, node);
        if (!try self.spelled(copied, span)) return;
        self.b.summary.targets = 1;
        try self.b.removeRoot(old.slot);
        try self.b.insertRoot(@intCast(slot), try self.arena.dupe(u8, out.items));
        if (self.losesTrivia(old.slot, span)) {
            try self.b.note(
                .edit_trivia_lost,
                .warning,
                span,
                "(section :name {s}) moves as its value, which carries no comment: one inside " ++
                    "it, or on the lines that lead it, is lost",
                .{x.name},
            );
        }
        // The other side of the splice: the root lands after the run that
        // led the one in front of which it lands, and a comment in that run
        // is handed to it.
        if (self.landsUnderComment(old.slot, at.slot, before)) |landing| {
            try self.b.note(
                .edit_trivia_lost,
                .warning,
                span,
                "(section :name {s}) comes to stand under the comment that led {s}: a moved " ++
                    "root takes the lines above the one it lands in front of",
                .{ x.name, try self.rootNamed(landing) },
            );
        }
    }

    /// The root a moved root comes to stand UNDER: the one it lands in
    /// front of, when a comment leads that one — which the splice hands to
    /// the moved root, so the comment comes to introduce it. That root is
    /// the pivot for `before` and the one after the pivot for `after`,
    /// counted in the list as it stands; a root appended last lands in
    /// front of none. `moved` is never it: a root already there is refused
    /// before this is asked.
    fn landsUnderComment(self: *Ctx, moved: u32, pivot: u32, before: bool) ?u32 {
        if (!before and pivot + 1 >= self.tree.root.len) return null;
        const landing = if (before) pivot else pivot + 1;
        if (landing == moved) return null;
        const span = self.tree.spanOf(self.tree.root[landing]);
        const above = if (landing > 0) self.tree.spanOf(self.tree.root[landing - 1]).end else 0;
        return if (hasComment(self.tree.source[above..span.start])) landing else null;
    }

    /// A root as a message names it: the section it declares, or "the next
    /// root" for a form that is not one. Arena-owned.
    fn rootNamed(self: *Ctx, root: u32) Error![]const u8 {
        const span = self.tree.spanOf(self.tree.root[root]);
        for (self.d.sections) |s| {
            if (s.span.start != span.start or s.span.end != span.end) continue;
            return try std.fmt.allocPrint(self.arena, "(section :name {s})", .{s.name});
        }
        return "the next root";
    }

    /// The refusal of every operation that names a section by `:name` —
    /// `reorder`'s `name`, `after` and `before` alike — when none holds it.
    fn refuseNoSection(self: *Ctx, name: []const u8) Error!void {
        try self.b.refuse(
            .edit_range_empty,
            .{ .start = 0, .end = 0 },
            "nothing in this document is a section named {s}",
            .{name},
        );
    }

    /// Whether moving root `root` would lose a comment: one inside the
    /// form, or in the run that leads it — from the previous root's end,
    /// or the start of the document — which `remove_root` deletes with the
    /// root. The run AFTER it belongs to the next root and stays.
    fn losesTrivia(self: *Ctx, root: u32, span: Diag.Span) bool {
        const above = if (root > 0) self.tree.spanOf(self.tree.root[root - 1]).end else 0;
        const source = self.tree.source;
        return hasComment(source[span.start..span.end]) or hasComment(source[above..span.start]);
    }

    fn symbolJson(self: *Ctx, text: []const u8) Error![]const u8 {
        var out: value.Buf = .empty;
        defer out.deinit(self.gpa);
        try value.symbol(self.gpa, &out, text);
        return self.arena.dupe(u8, out.items);
    }

    // ---- landmarks re-pointed ----

    /// What a retarget reaches, and what it leaves: the rewrites in
    /// document order, how many things the selection resolved to, and the
    /// targets that were positioned literally — how many, and the first.
    const Found = struct {
        rewrites: []const Rewrite,
        reached: u32,
        literal: u32,
        first_literal: ?Diag.Span,
    };

    /// `retarget`: re-point the relations the selection reaches at the
    /// landmark `x.to` names.
    ///
    /// Nothing about a relation changes but its landmark's NAME — the edge
    /// stays, the offset is carried as written — so the edit is the
    /// smallest there is: a `replace` of the landmark TOKEN, at the
    /// address of wherever the author wrote it (a keyframe's `:at`, a
    /// section's `:until`, a formula lane's `:expr`). The relation keeps
    /// its layout, the expression around an origin keeps every byte, and a
    /// comment inside it survives.
    ///
    /// The document as the retarget LEAVES it is asked what a landmark's
    /// move is asked (`moveAll`), before a single action: its landmark
    /// table is built with the rewrites in place of the document's
    /// relations (`afterOf`), and over it every relation left as written
    /// must still land (`refuseStranded`) and no section may close before
    /// it opens (`refuseReversed`). Two more are the retarget's own, and
    /// come first: the landmark has to exist, and the rewrites may not put
    /// the landmarks on a circle — neither of which has a table to be
    /// asked of. One refusal in all: the first fact that stops it.
    fn retarget(self: *Ctx, x: Op.Retarget) Error!void {
        const found = (try self.rewritesOf(x)) orelse return;
        defer self.gpa.free(found.rewrites);
        self.b.summary.targets = found.reached;
        if (found.rewrites.len == 0) {
            try self.refuseNothingToRetarget(x, found);
            return;
        }

        // One refusal: the first fact that stops the retarget is the one
        // said, and nothing that follows from it is said beside it.
        try self.refuseDangling(found.rewrites);
        if (self.b.summary.refused) return;
        try self.refuseCycle(found.rewrites);
        if (self.b.summary.refused) return;
        const shift: Shift = .{ .rewrites = found.rewrites };
        const table = try self.afterOf(shift);
        try self.refuseStranded(&table, shift);
        if (self.b.summary.refused) return;
        try self.refuseReversed(&table);
        if (self.b.summary.refused) return;

        // Document order, as a rename's writes: a retarget touches tokens
        // all over a document, and the order it touches them in is the
        // document's own. The write is `tokenSwaps`'s — a landmark's
        // `rename` makes the same one.
        const json = try self.symbolJson(x.to);
        var writes: std.ArrayList(Write) = .empty;
        if (!try self.tokenSwaps(&writes, found.rewrites, json)) return;
        std.sort.insertion(Write, writes.items, {}, byDocumentOrder);
        for (writes.items) |w| try self.b.replace(w.site, w.json);

        // What was positioned literally is not the operation's business,
        // and a host wants to know it saw those targets: said, not refused.
        if (found.literal > 0) {
            try self.b.note(
                .edit_range_empty,
                .info,
                found.first_literal.?,
                "{d} target(s) in the selection are positioned literally and were left alone",
                .{found.literal},
            );
        }
    }

    /// The relations the selection reaches, in document order: every
    /// resolved target's `at_rel`, a section's `until` relation, and the
    /// origins of every FORMULA lane the selection names — a formula lane
    /// has no content targets, so naming the lane is the question, and a
    /// `kinds` filter does not reach them. A `range` keeps the origins
    /// that resolve inside it. Of the relations, the ones of the edge
    /// asked for that do not already name the landmark are rewrites; the
    /// rest are passed over. Null after a refusal.
    ///
    /// The walk is the document's one (`relations`); what the selection
    /// reaches is read off it by owner.
    fn rewritesOf(self: *Ctx, x: Op.Retarget) Error!?Found {
        var r = try Select.resolve(self.gpa, self.d, x.sel);
        defer r.deinit();
        if (r.bound) |span| {
            try self.b.refuse(
                .edit_target_bound,
                span,
                "this lane's content lives in its anchor's file; inline it first",
                .{},
            );
            return null;
        }
        var found: Found = .{ .rewrites = &.{}, .reached = 0, .literal = 0, .first_literal = null };
        var out: std.ArrayList(Rewrite) = .empty;
        errdefer out.deinit(self.gpa);
        // Which targets a rewrite came from: one positioned literally and
        // reached by nothing else is left alone, and counted.
        const hit = try self.arena.alloc(bool, r.targets.len);
        @memset(hit, false);
        for (try self.relations()) |h| {
            if (h.owner == .origin) {
                if (try self.takeOrigin(&out, h, x)) found.reached += 1;
                continue;
            }
            const ti = among(r.targets, h.owner) orelse continue;
            if (try self.take(&out, h.rel, x, heldNode(self.d, h.owner))) hit[ti] = true;
        }
        found.reached += @intCast(r.targets.len);
        for (r.targets, hit) |t, reached| {
            if (reached or self.relationOf(t) != null) continue;
            if (found.literal == 0) found.first_literal = t.span;
            found.literal += 1;
        }
        // Where a reader meets them: the walk is the landmarks, the content
        // and the origins in turn, which is not the text's own order once a
        // selection spans both — and the first two refusals name "the first
        // relation it would rewrite".
        std.sort.insertion(Rewrite, out.items, {}, byRewriteStart);
        found.rewrites = try out.toOwnedSlice(self.gpa);
        return found;
    }

    /// Whether `h` — an origin's relation — is a rewrite. An origin is
    /// reached by NAMING its lane, as only a selection that names lanes
    /// asks about origins, and a `range` keeps the origins that resolve
    /// inside it. True when `h` is the origin's `from`, the one entry that
    /// counts the origin as reached: its `until` is the same origin.
    fn takeOrigin(self: *Ctx, out: *std.ArrayList(Rewrite), h: Held, x: Op.Retarget) Error!bool {
        const g = h.owner.origin;
        const lane = self.d.lanes[g.lane];
        const names = x.sel.lanes orelse return false;
        if (!Select.wanted(names, lane.name)) return false;
        if (!x.sel.covers(lane.origins[g.item].from_tick)) return false;
        _ = try self.take(out, h.rel, x, null);
        return !g.until;
    }

    /// Whether `rel` is one the retarget re-points — of the edge asked
    /// for, and not on the landmark already — and, if so, a rewrite
    /// recorded. `node` is the landmark it positions, if it positions one.
    fn take(
        self: *Ctx,
        out: *std.ArrayList(Rewrite),
        rel: doc.Relation,
        x: Op.Retarget,
        node: ?usize,
    ) Error!bool {
        if (x.edge) |edge| {
            if (rel.edge != edge) return false;
        }
        if (std.mem.eql(u8, rel.target, x.to)) return false;
        try out.append(self.gpa, .{ .rel = rel, .to = x.to, .node = node });
        return true;
    }

    /// Nothing in the selection is written against another landmark —
    /// every target of it positioned literally, or already on the one
    /// named, or no relation reached at all.
    fn refuseNothingToRetarget(self: *Ctx, x: Op.Retarget, found: Found) Error!void {
        const span = self.selectionSpan(x.sel);
        if (found.literal > 0) {
            try self.b.refuse(
                .edit_range_empty,
                span,
                "nothing to retarget: {d} target(s) in the selection are positioned literally",
                .{found.literal},
            );
            return;
        }
        try self.b.refuse(
            .edit_range_empty,
            span,
            "nothing to retarget: the selection names no relation written against another landmark",
            .{},
        );
    }

    /// `"to"` has to be a landmark of each relation's KIND — a section's
    /// `:name` for a `(start …)` or an `(end …)`, a cue's `:id` for an
    /// `(at-cue …)` — or the write would leave a name nothing declares.
    /// Refused on the first relation it would rewrite, in document order,
    /// at that relation's landmark token.
    fn refuseDangling(self: *Ctx, rewrites: []const Rewrite) Error!void {
        for (rewrites) |r| {
            const named = if (r.rel.edge == .at_cue)
                cueWithId(self.d, r.to) != null
            else
                sectionNamed(self.d, r.to) != null;
            if (named) continue;
            var text: std.Io.Writer.Allocating = .init(self.arena);
            r.rel.write(&text.writer) catch return error.OutOfMemory;
            const missing = if (r.rel.edge == .at_cue)
                "no cue has the id"
            else
                "no section is named";
            try self.b.refuse(
                .edit_reference_dangling,
                r.rel.target_span,
                "{s} `{s}`, so {s} cannot be re-pointed at it",
                .{ missing, r.to, text.written() },
            );
            return;
        }
    }

    /// The rewrite that would put the landmarks on a circle: the edge it
    /// defines comes to wait on itself through the relations that position
    /// the landmarks. Only a relation that positions a landmark can, and
    /// only through a rewrite — the document loaded, so every circle in
    /// what it would become passes through one. The loader's own code for
    /// the fact and the loader's own path, `x.end → y.start → x.end`: the
    /// loop from the relation that closes it back round to itself.
    fn refuseCycle(self: *Ctx, rewrites: []const Rewrite) Error!void {
        for (rewrites) |r| {
            const k = r.node orelse continue;
            const target = landmarkNode(self.d, r.moved()) orelse continue;
            const path = (try self.waitsOn(rewrites, target, k)) orelse continue;
            var text: std.Io.Writer.Allocating = .init(self.arena);
            self.writeNodeTo(&text.writer, k) catch return error.OutOfMemory;
            for (path) |member| {
                text.writer.writeAll(" → ") catch return error.OutOfMemory;
                self.writeNodeTo(&text.writer, member) catch return error.OutOfMemory;
            }
            try self.b.refuse(
                .reference_cycle,
                r.rel.span,
                "relations wait on each other in a circle: {s}",
                .{text.written()},
            );
            return;
        }
    }

    /// Whether landmark node `from` waits on node `to` through the
    /// relations that position the landmarks, with `rewrites` in force —
    /// and the path it takes, `from … to`. A breadth-first search, lowest
    /// node first at every branch, as the resolver's own walk is, so the
    /// path a refusal carries is the one the reload would have reported.
    /// Null when it does not.
    fn waitsOn(self: *Ctx, rewrites: []const Rewrite, from: usize, to: usize) Error!?[]const usize {
        const n = 2 * self.d.sections.len + self.d.cues.len;
        const arena = self.arena;
        const queue = try arena.alloc(usize, n);
        const prev = try arena.alloc(usize, n);
        const seen = try arena.alloc(bool, n);
        @memset(seen, false);
        queue[0] = from;
        seen[from] = true;
        prev[from] = from;
        var head: usize = 0;
        var tail: usize = 1;
        // Bounded by the node count: a node enters the queue at most once.
        while (head < tail) : (head += 1) {
            const at = queue[head];
            if (at == to) return try trail(arena, from, to, prev);
            for (self.waitsOnNodes(rewrites, at)) |dep| {
                const named = dep orelse continue;
                if (seen[named]) continue;
                seen[named] = true;
                prev[named] = at;
                queue[tail] = named;
                tail += 1;
            }
        }
        return null;
    }

    /// What landmark node `k` waits on, with `rewrites` in force: a
    /// section's END on its own start — a `:dur` end is measured from it,
    /// and so is every other — and any edge on the landmark its relation
    /// names. The resolver's own two (`Relations.Work.dependencies`), in
    /// its order.
    fn waitsOnNodes(self: *Ctx, rewrites: []const Rewrite, k: usize) [2]?usize {
        const sections = 2 * self.d.sections.len;
        const is_end = k < sections and k % 2 == 1;
        var rel: ?doc.Relation = null;
        if (k < sections) {
            const s = self.d.sections[k / 2];
            if (is_end) {
                if (s.until) |u| switch (u) {
                    .relation => |r| rel = r,
                    .literal => {},
                };
            } else {
                rel = s.at_rel;
            }
        } else {
            rel = self.d.cues[k - sections].at_rel;
        }
        const named = if (rel) |written|
            landmarkNode(self.d, relationUnder(.{ .rewrites = rewrites }, written))
        else
            null;
        return .{ if (is_end) k - 1 else null, named };
    }

    /// A landmark node as a path spells it — the landmark itself, never
    /// the relation that waits on it: `x.start`, `x.end` or `cue k`.
    fn writeNodeTo(self: *Ctx, writer: anytype, k: usize) !void {
        const sections = 2 * self.d.sections.len;
        if (k >= sections) {
            // A cue nothing can name is no relation's target, so it is
            // never on a path: the id is there.
            try writer.print("cue {s}", .{self.d.cues[k - sections].id.?});
            return;
        }
        const section = self.d.sections[k / 2];
        try writer.print("{s}.{s}", .{ section.name, if (k % 2 == 1) "end" else "start" });
    }

    // ---- binding ----

    fn bind(self: *Ctx, x: Op.Bind) Error!void {
        const li = self.laneByName(x.lane) orelse {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "no lane is named {s}",
                .{x.lane},
            );
            return;
        };
        const lane = self.d.lanes[li];
        // Content has ONE home (plan 04): a lane that carries its own
        // notes cannot also read them from a file.
        if (lane.notes.len + lane.keyframes.len + lane.clips.len > 0) {
            try self.b.refuse(
                .edit_would_duplicate,
                lane.span,
                "this lane carries its own content; binding it would give that content two homes",
                .{},
            );
            return;
        }
        const w = (try self.where(lane.span)) orelse return;
        try self.b.setKeyword(w.site, "from", try self.symbolJson(x.anchor));
        switch (x.address) {
            .smf => |a_| {
                try self.b.setKeyword(w.site, "track", try self.intJson(a_.track));
                try self.b.setKeyword(w.site, "ch", try Op.channelsJson(self.arena, a_.ch));
                if (a_.key) |key| try self.b.setKeyword(w.site, "key", try self.intJson(key));
                if (a_.curve) |curve| switch (curve) {
                    .cc => |n| try self.b.setKeyword(w.site, "cc", try self.intJson(n)),
                    .cc14 => |pair| try self.b.setKeyword(
                        w.site,
                        "cc",
                        try std.fmt.allocPrint(self.arena, "[{d},{d}]", .{ pair[0], pair[1] }),
                    ),
                    .bend => try self.b.setKeyword(w.site, "bend", "true"),
                    .pressure => try self.b.setKeyword(w.site, "pressure", "true"),
                    .velocity => try self.b.setKeyword(w.site, "velocity", "true"),
                };
            },
            .it => |a_| {
                try self.b.setKeyword(
                    w.site,
                    "channel",
                    try self.intJson(@as(i64, a_.channel) + 1),
                );
                if (a_.column) |column| try self.b.setKeyword(
                    w.site,
                    "column",
                    try self.symbolJson(@tagName(column)),
                );
                if (a_.fx) |fx| {
                    var out: value.Buf = .empty;
                    defer out.deinit(self.gpa);
                    try value.string(self.gpa, &out, &.{fx});
                    try self.b.setKeyword(w.site, "fx", out.items);
                }
            },
        }
    }

    /// `materialize` belongs to `ops_bound.zig`, which is the front
    /// door every host comes through (`edit.plan`). This entry point
    /// plans NATIVE content, and a lane's native content is exactly what
    /// materialize does not have yet.
    fn materializeElsewhere(self: *Ctx, x: Op.Materialize) Error!void {
        const span = if (self.laneByName(
            x.lane,
        )) |li| self.d.lanes[li].span else Diag.Span{ .start = 0, .end = 0 };
        try self.b.refuse(
            .sjon_diagnostic,
            span,
            "materialize reads an anchor's events; plan it through edit.plan, which routes it " ++
                "to ops_bound",
            .{},
        );
    }

    fn unbind(self: *Ctx, x: Op.Unbind) Error!void {
        const li = self.laneByName(x.lane) orelse {
            try self.b.refuse(
                .edit_range_empty,
                .{ .start = 0, .end = 0 },
                "no lane is named {s}",
                .{x.lane},
            );
            return;
        };
        const lane = self.d.lanes[li];
        if (lane.binding == null) {
            try self.b.refuse(.edit_range_empty, lane.span, "this lane is not bound", .{});
            return;
        }
        if (lane.notes.len + lane.keyframes.len + lane.clips.len > 0) {
            try self.b.refuse(
                .edit_would_duplicate,
                lane.span,
                "this lane carries content beside its binding",
                .{},
            );
            return;
        }
        const w = (try self.where(lane.span)) orelse return;
        try self.b.removeKeyword(w.site, "from");
        // Only the keys the document actually wrote: a plan says what it
        // changes and nothing else.
        for (address_keys) |key| {
            if (self.keyText(lane.span, key) == null) continue;
            try self.b.removeKeyword(w.site, key);
        }
    }
};

/// Where every landmark edge sits ONCE A PLAN HAS LANDED: what a relation
/// on a form the plan is writing is re-measured from.
///
/// The landmark a relation names may be moving in the SAME plan — a
/// whole-lane retime takes the section and the keyframe written against
/// it — and an offset measured from where the landmark IS would be wrong
/// by exactly the landmark's own move. So the plan is read once, up
/// front, into this table (`Ctx.afterOf`): each section's start, each end
/// by the closing it was written with, each cue. The slices are the plan
/// arena's.
const After = struct {
    start: []i64,
    end: []i64,
    cue: []i64,

    /// The tick `rel`'s landmark edge is at, or null when no form
    /// declares it. `d` is the document the table was built from.
    fn landmark(self: *const After, d: *const doc.Doc, rel: doc.Relation) ?i64 {
        if (rel.edge == .at_cue) {
            const i = cueWithId(d, rel.target) orelse return null;
            return self.cue[i];
        }
        const i = sectionNamed(d, rel.target) orelse return null;
        return if (rel.edge == .end) self.end[i] else self.start[i];
    }
};

/// How a plan moves the landmarks: the batch `moveAll` is about to plan,
/// where only the forms it names move; `stretch`'s mapping, which every
/// tick goes through; or `retarget`'s rewrites, which move no form and
/// change the RELATIONS that position them instead. No rewrites is the
/// document as it stands — the table a `duplicate` measures a copy from.
const Shift = union(enum) {
    batch: []const Ctx.Move,
    stretch: struct { x: Op.Stretch, growth: i64 },
    rewrites: []const Rewrite,
};

/// One relation a `retarget` re-points: the relation as the document wrote
/// it, and the landmark it will name instead. Its edge and its offset are
/// carried as written — the name is the one thing that changes.
const Rewrite = struct {
    rel: doc.Relation,
    to: []const u8,
    /// The landmark node the relation POSITIONS — a section's start, its
    /// end, a cue — in the resolver's own numbering (`landmarkNode`), or
    /// null for a relation on content or inside an expression, which
    /// positions no landmark and so can close no circle.
    node: ?usize = null,

    /// The relation as the retarget leaves it: what has to land, and what
    /// a message about it names.
    fn moved(self: Rewrite) doc.Relation {
        var out = self.rel;
        out.target = self.to;
        return out;
    }
};

/// One child of one of the timeline's lanes, as an `Owner` names it.
const Spot = struct { lane: u32, item: u32 };

/// The form a relation belongs to: where it is written, and what a plan
/// that moves, renames or removes that form does to it.
const Owner = union(enum) {
    /// A section's `:at` (`end` false) or its relational `:until`.
    section: struct { item: u32, end: bool },
    /// A cue's `:at`.
    cue: u32,
    note: Spot,
    keyframe: Spot,
    clip: Spot,
    event: Spot,
    /// A `(place …)`'s `:at`.
    place: u32,
    /// A formula lane's origin: its `from`, or the `until` a `progress`
    /// window ends on. `item` is the origin among the lane's.
    origin: struct { lane: u32, item: u32, until: bool },
};

/// One relation the document holds, and the form it belongs to — what
/// `Ctx.relations` walks, in its one pass over the document.
const Held = struct { rel: doc.Relation, owner: Owner };

/// What `edit_name_taken` says, per kind of name: each the rule the loader
/// holds that name to.
const section_taken = "a section named `{s}` is already declared; a section's :name is the " ++
    "landmark every (start …) and (end …) resolves to, so two of one name would be two landmarks";
const scene_taken = "a pass-through (scene …) named `{s}` is already in the document; a section " ++
    "exports to a scene of its own name";
const cue_taken = "a cue with the id `{s}` is already declared; a cue's :id is the landmark " ++
    "every (at-cue …) resolves to";
const lane_taken = "a lane named `{s}` is already declared; a lane's name is unique across the " ++
    "timeline's lanes";
const phrase_lane_taken = "phrase `{s}` already has a lane named `{s}`; a phrase lane's name is " ++
    "what its binds resolve by";
const phrase_taken = "a phrase named `{s}` is already declared; a phrase's :name is what every " ++
    "clip's :phrase and every placement names";
const anchor_taken = "an anchor with the id `{s}` is already declared; an anchor's :id is what " ++
    "a :conductor and a bound lane's :from name";

/// The form `o` holds its relation on, as a selection's target — what
/// `checkKept` asks whether the plan moves or re-spells. Null for an
/// origin, which no plan re-spells (a formula lane's expression is the
/// author's), and for an event, which no selection reaches.
fn heldTarget(d: *const doc.Doc, o: Owner) ?Select.Target {
    return switch (o) {
        .section => |s| sectionTarget(s.item, d.sections[s.item]),
        .cue => |j| cueTarget(j, d.cues[j]),
        .note => |s| contentTarget(.note, "notes", d, s),
        .keyframe => |s| contentTarget(.keyframe, "keyframes", d, s),
        .clip => |s| contentTarget(.clip, "clips", d, s),
        .place => |i| .{
            .kind = .place,
            .lane = null,
            .item = i,
            .at = d.places[i].at,
            .dur = 0,
            .key = null,
            .span = d.places[i].span,
        },
        .origin, .event => null,
    };
}

/// A lane child as `Select.resolve` would have resolved it — `strandedIn`'s
/// target, which asks only whether the plan moves the form.
fn contentTarget(
    comptime kind: Select.Kind,
    comptime field: []const u8,
    d: *const doc.Doc,
    s: Spot,
) Select.Target {
    const item = @field(d.lanes[s.lane], field)[s.item];
    return .{
        .kind = kind,
        .lane = s.lane,
        .item = s.item,
        .at = item.at,
        .dur = if (@hasField(@TypeOf(item), "dur")) item.dur else 0,
        .key = if (kind == .note) item.key else null,
        .span = item.span,
    };
}

/// Whether `t` IS the form `o` names: the same item of the same kind. A
/// section's two relations share one form, so one target owns both.
fn owns(t: Select.Target, o: Owner) bool {
    return switch (o) {
        .section => |s| t.kind == .section and t.item == s.item,
        .cue => |j| t.kind == .cue and t.item == j,
        .place => |i| t.kind == .place and t.item == i,
        .origin, .event => false,
        .note => |s| t.kind == .note and t.lane == s.lane and t.item == s.item,
        .keyframe => |s| t.kind == .keyframe and t.lane == s.lane and t.item == s.item,
        .clip => |s| t.kind == .clip and t.lane == s.lane and t.item == s.item,
    };
}

/// The place `o`'s form holds among `targets` — the selection resolved to
/// it, or the removal takes it — or null when it is not one of them. A
/// linear scan, the profile of this file's other passes over content: a
/// document holds a few hundred targets and a plan reaches a handful of
/// relations.
fn among(targets: []const Select.Target, o: Owner) ?usize {
    for (targets, 0..) |t, i| {
        if (owns(t, o)) return i;
    }
    return null;
}

/// The landmark node `o`'s relation POSITIONS, in the resolver's own
/// numbering (`landmarkNode`): a section's start is `2i`, its end `2i + 1`,
/// and a cue's is `2n + j`. Null for everything else — content and origins
/// position no landmark, and so can close no circle.
fn heldNode(d: *const doc.Doc, o: Owner) ?usize {
    return switch (o) {
        .section => |s| @as(usize, 2) * s.item + @as(usize, @intFromBool(s.end)),
        .cue => |j| 2 * d.sections.len + @as(usize, j),
        else => null,
    };
}

/// The lane of phrase `p` called `name`, or null when the phrase has none.
fn phraseLane(p: doc.Phrase, name: []const u8) ?doc.Lane {
    for (p.lanes) |lane| {
        if (std.mem.eql(u8, lane.name, name)) return lane;
    }
    return null;
}

/// Whether two relations are held by the form a message names alike: a
/// lane holds every one of its children's, and everything else is one
/// form per owner — a section's two edges read differently.
fn sameHolder(a: Owner, b: Owner) bool {
    return switch (a) {
        inline .note, .keyframe, .clip, .event => |x| switch (b) {
            inline .note, .keyframe, .clip, .event => |y| x.lane == y.lane,
            else => false,
        },
        else => std.meta.eql(a, b),
    };
}

/// Whether `text` holds a comment: a `;` to the end of its line, or a
/// `#|` block, outside a string literal — a `;` or a `#` inside one is the
/// author's own text, backslash escapes and all.
fn hasComment(text: []const u8) bool {
    var in_string = false;
    var i: usize = 0;
    // Bounded by the text's length: every step consumes one byte, and an
    // escaped quote the one after it.
    while (i < text.len) : (i += 1) {
        if (in_string) {
            if (text[i] == '\\') i += 1 else if (text[i] == '"') in_string = false;
        } else if (text[i] == '"') {
            in_string = true;
        } else if (text[i] == ';') {
            return true;
        } else if (text[i] == '#' and i + 1 < text.len and text[i + 1] == '|') {
            return true;
        }
    }
    return false;
}

/// `rel` as the plan leaves it: the document's own, or — under a
/// retarget — the landmark it is re-pointed at. A relation is told apart
/// by the span of its form, which is one occurrence in one text. Never
/// null: a plan re-points a relation or leaves it, and never erases one.
fn relationUnder(shift: Shift, rel: doc.Relation) doc.Relation {
    return switch (shift) {
        .rewrites => |list| if (rewriteOf(list, rel)) |r| r.moved() else rel,
        else => rel,
    };
}

/// The rewrite that re-points `rel`, if `rewrites` holds one.
fn rewriteOf(rewrites: []const Rewrite, rel: doc.Relation) ?Rewrite {
    for (rewrites) |r| {
        if (r.rel.span.start == rel.span.start and r.rel.span.end == rel.span.end) return r;
    }
    return null;
}

/// The landmark node `rel` names, in the resolver's own numbering
/// (`Relations.Work`): section `i`'s start is `2i`, its end `2i + 1`, and
/// cue `j` of `n` sections is `2n + j`. Null when no form declares it.
fn landmarkNode(d: *const doc.Doc, rel: doc.Relation) ?usize {
    if (rel.edge == .at_cue) {
        const j = cueWithId(d, rel.target) orelse return null;
        return 2 * d.sections.len + j;
    }
    const i = sectionNamed(d, rel.target) orelse return null;
    return 2 * @as(usize, i) + @intFromBool(rel.edge == .end);
}

/// A section's `Select.Target`, from the document by index — what the
/// landmark table is built from, for forms no selection named.
fn sectionTarget(i: usize, s: doc.Section) Select.Target {
    return .{
        .kind = .section,
        .lane = null,
        .item = @intCast(i),
        .at = s.at,
        .dur = s.dur,
        .key = null,
        .span = s.span,
    };
}

/// A cue's `Select.Target`, as `sectionTarget` builds a section's.
fn cueTarget(j: usize, c: doc.Cue) Select.Target {
    return .{
        .kind = .cue,
        .lane = null,
        .item = @intCast(j),
        .at = c.at,
        .dur = 0,
        .key = null,
        .span = c.span,
    };
}

/// The FIRST section declared under `name` — the landmark, as SJON's own
/// index resolves it (a later duplicate is the manifest's complaint), or
/// null when none is.
fn sectionNamed(d: *const doc.Doc, name: []const u8) ?u32 {
    for (d.sections, 0..) |s, i| {
        if (std.mem.eql(u8, s.name, name)) return @intCast(i);
    }
    return null;
}

/// The first cue whose `:id` is `id`, or null when none is.
fn cueWithId(d: *const doc.Doc, id: []const u8) ?u32 {
    for (d.cues, 0..) |c, i| {
        const declared = c.id orelse continue;
        if (std.mem.eql(u8, declared, id)) return @intCast(i);
    }
    return null;
}

/// Where `rel`'s landmark edge sits in the document as it stands — the
/// tick its offset last landed from — or null when no form declares it.
fn landmarkNow(d: *const doc.Doc, rel: doc.Relation) ?i64 {
    if (rel.edge == .at_cue) return d.cues[cueWithId(d, rel.target) orelse return null].at;
    const s = d.sections[sectionNamed(d, rel.target) orelse return null];
    return if (rel.edge == .end) s.at +| s.dur else s.at;
}

/// The token a refusal about a relation's OFFSET points at: the offset's
/// own when one is written, the relation's whole form when it is about to
/// gain one (an unwritten offset has an empty span).
fn offsetToken(rel: doc.Relation) Diag.Span {
    return if (rel.offset_span.end > rel.offset_span.start) rel.offset_span else rel.span;
}

/// The token the LOADER points a landing's failure at (`Relations`'s own
/// reports): the whole relation for a landing off the grid, the offset for
/// one it refuses.
fn loaderToken(rel: doc.Relation, why: Relations.Failure) Diag.Span {
    return switch (why) {
        .negative, .overflow => rel.span,
        else => offsetToken(rel),
    };
}

/// Whether `targets` are placements and nothing else — the selection an
/// operation about another kind has nothing to do with.
fn onlyPlaces(targets: []const Select.Target) bool {
    if (targets.len == 0) return false;
    for (targets) |t| {
        if (t.kind != .place) return false;
    }
    return true;
}

/// Whether `m` asks its target for a LENGTH that changes something — the
/// one case a `:until` section's end is the plan's to set rather than its
/// landmark's to give.
fn asksLength(m: Ctx.Move, t: Select.Target) bool {
    const dur = m.dur orelse return false;
    return m.to != t.at or dur != t.dur;
}

/// `slot` takes `tick`; true when that was a change.
fn put(slot: *i64, tick: i64) bool {
    if (slot.* == tick) return false;
    slot.* = tick;
    return true;
}

/// The keys an address can put on a lane, in the order the schema
/// declares them — the set `unbind` takes off again, and the set
/// `ops_bound.materialize` takes off with it. Shared so the two cannot
/// drift apart into two answers about one lane.
pub const address_keys = [_][]const u8{
    "track",    "ch",       "key",     "cc",     "bend",
    "pressure", "velocity", "channel", "column", "fx",
};

/// Who keeps its slot, over a container's children in slot order:
/// `finals[k]` is where child `k` lands and `moved[k]` whether a move put
/// it there. An UNMOVED child always keeps its slot — the plan never
/// reorders a document it did not write (plan 07's risk note) — and a
/// moved one does while it still sits between the last child that kept
/// its slot and the next child that will. The one rule behind
/// `moveInLane` and `ops_bound.moveEvents`; the answer is `arena`'s.
pub fn keptSlots(arena: std.mem.Allocator, finals: []const i64, moved: []const bool) Error![]bool {
    std.debug.assert(finals.len == moved.len);
    const keep = try arena.alloc(bool, finals.len);
    var last: i64 = std.math.minInt(i64);
    for (0..finals.len) |k| {
        if (!moved[k]) {
            keep[k] = true;
            last = finals[k];
            continue;
        }
        var next: i64 = std.math.maxInt(i64);
        for (k + 1..finals.len) |n| {
            if (moved[n]) continue;
            next = finals[n];
            break;
        }
        keep[k] = finals[k] >= last and finals[k] <= next;
        if (keep[k]) last = finals[k];
    }
    // Nothing the batch left alone is reordered.
    for (moved, keep) |m, kept| std.debug.assert(m or kept);
    return keep;
}

/// The positional index a child landing at `to` takes among `ats`, the
/// ticks a container's children have in slot order: before the first one
/// past `to`, or at the end. Ties go AFTER what is already there, which
/// is what keeps an insert from reordering the neighbours the document
/// has.
pub fn slotAmong(ats: []const i64, to: i64) u32 {
    for (ats, 0..) |at, i| {
        if (at > to) return @intCast(i);
    }
    return @intCast(ats.len);
}

fn bySlot(_: void, x: Child, y: Child) bool {
    return x.slot < y.slot;
}

/// Two children of one lane by where they are GOING — the order a batch
/// of inserts has to land in.
fn byFinal(finals: []const i64, x: usize, y: usize) bool {
    return finals[x] < finals[y];
}

fn byDocumentOrder(_: void, x: Ctx.Write, y: Ctx.Write) bool {
    return locate.Site.order(x.site, y.site) == .lt;
}

/// Two rewrites by where their relations sit in the document.
fn byRewriteStart(_: void, x: Rewrite, y: Rewrite) bool {
    return x.rel.span.start < y.rel.span.start;
}

/// Two held relations by where their forms sit in the document.
fn byRelationStart(_: void, x: Held, y: Held) bool {
    return x.rel.span.start < y.rel.span.start;
}

/// The walked path `from … to`, read back through the parents.
fn trail(
    arena: std.mem.Allocator,
    from: usize,
    to: usize,
    prev: []const usize,
) Error![]const usize {
    var out: std.ArrayList(usize) = .empty;
    var at = to;
    while (true) {
        // Bounded by the node count: a node is visited once, so the chain
        // of parents ends at `from` — whose parent is itself — within it.
        try out.append(arena, at);
        if (at == from) break;
        at = prev[at];
    }
    std.mem.reverse(usize, out.items);
    return out.items;
}

/// Where a stretch puts one tick: before the range it stays, inside it
/// it scales from the range's start, after it it moves by the growth.
/// Saturating throughout: `from`, `to` and the ratio are user numbers,
/// and `tick - x.from` alone overflowed for a `from` of `minInt`
/// (`Op.offGrid` refuses that at the entry now, and this is the second
/// belt: a defect of the ARITHMETIC is fixed in the arithmetic). A
/// saturated answer is then off the grid, which `positionJson` records
/// and `planWith` refuses.
fn stretched(x: Op.Stretch, growth: i64, tick: i64, inexact: *u32) i64 {
    if (tick < x.from) return tick;
    if (tick >= x.to) return tick +| growth;
    return x.from +| scaleTicks(tick -| x.from, x.p, x.q, inexact);
}

/// `n · p / q`, rounded to NEAREST with ties to EVEN, counting the
/// roundings.
///
/// Ties to even for `Pos.tickFromQuarters`' reason: a scaled document
/// must not drift in one direction when it is scaled back, and every
/// other rounding in this repo that has a choice makes the same one. The
/// product is taken in `i128`, so a tick near the grid ceiling times a
/// large numerator cannot wrap.
///
/// It can, however, exceed `i64` — `{"to":9223372036854775807,"p":
/// 4294967295}` is user input like any other — so the way back down
/// SATURATES rather than asserting. Saturating and not wrapping is what
/// lets `stretch` see it: the result is then far past `Grid.MAX_TICK` and
/// the caller refuses with `tick_overflow` before a single action is
/// written (plan 03: "past it is a `tick_overflow` diagnostic, never a
/// wrap").
fn scaleTicks(n: i64, p: u32, q: u32, inexact: *u32) i64 {
    if (q == 0) return n;
    const num = @as(i128, n) * @as(i128, p);
    const den = @as(i128, q);
    const quo = @divFloor(num, den);
    const rem = num - quo * den;
    if (rem == 0) return saturated(quo);
    inexact.* += 1;
    const twice = rem * 2;
    const up = if (twice > den) true else if (twice < den) false else @rem(quo, 2) != 0;
    return saturated(if (up) quo + 1 else quo);
}

/// An `i128` back down to the tick domain, pinned at either end.
fn saturated(x: i128) i64 {
    return std.math.cast(i64, x) orelse
        if (x > 0) std.math.maxInt(i64) else std.math.minInt(i64);
}

// ---------------------------------------------------------------------------

const test_support = @import("test_support.zig");
const apply = @import("apply.zig");

const TPQ = Grid.TPQ;

/// Plan `op` over the native fixture, pin the actions as text, and pin
/// the document the plan produces, byte for byte.
fn expectPlan(op: Op.Op, want_actions: []const u8, want_text: []const u8) !void {
    return expectPlanOn(test_support.native, op, want_actions, want_text);
}

fn expectPlanOn(
    source: [:0]const u8,
    op: Op.Op,
    want_actions: []const u8,
    want_text: []const u8,
) !void {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer p.deinit();

    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(want_actions, actions);

    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(want_text, applied.text);
}

/// One region of the fixture, and what the edit makes of it.
const Region = struct { from: []const u8, to: []const u8 };

/// The fixture with `regions` replaced — the expected document, spelled
/// as the edit rather than as a whole second copy. Each `from` must
/// occur exactly once, so a test cannot quietly pin the wrong one.
fn edited(gpa: std.mem.Allocator, regions: []const Region) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, test_support.native);
    for (regions) |r| {
        const at = std.mem.indexOf(u8, out.items, r.from) orelse return error.NoSuchRegion;
        const rest = out.items[at + r.from.len ..];
        if (std.mem.indexOf(u8, rest, r.from) != null) return error.AmbiguousRegion;
        try out.replaceRange(gpa, at, r.from.len, r.to);
    }
    return out.toOwnedSlice(gpa);
}

fn expectEdit(op: Op.Op, want_actions: []const u8, regions: []const Region) !void {
    const gpa = testing.allocator;
    const want = try edited(gpa, regions);
    defer gpa.free(want);
    try expectPlan(op, want_actions, want);
}

test "ops: insert a note at the sorted index of its lane" {
    try expectEdit(
        .{ .insert = .{ .lane = "flash", .what = .{ .note = .{
            .at = 3 * TPQ,
            .dur = @divExact(TPQ, 2),
            .key = 40,
            .vel = 100,
        } } } },
        \\[
        \\{"op":"insert_positional","root":6,"path":[],"index":3,"value":{"$form":"note","at":{"$num":[3,"q"]},"dur":{"$num":[0.5,"q"]},"key":40,"vel":100}}
        \\]
        \\
    ,
        &.{.{
            .from = "  (clip :at 4q :phrase fill :repeat 2))",
            .to = "  (note :at 3q :dur 0.5q :key 40 :vel 100)\n  (clip :at 4q :phrase fill " ++
                ":repeat 2))",
        }},
    );
}

test "ops: remove takes its targets right to left and leaves the lane" {
    try expectEdit(
        .{
            .remove = .{
                .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 2 * TPQ } },
            },
        },
        \\[
        \\{"op":"remove_positional","root":6,"path":[],"index":0},
        \\{"op":"remove_positional","root":6,"path":[],"index":1}
        \\]
        \\
    ,
        &.{.{
            .from = "  ; the downbeat\n  (note :at 0q :dur 0.5q :key 36 :vel 110)\n  (note :at " ++
                "1q :dur 0.5q :key 60 :vel 90)\n",
            .to = "",
        }},
    );
}

test "ops: retime keeps the sorted order, so the node keeps its comments" {
    try expectEdit(
        .{ .retime = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 1 } },
            .delta = @divExact(TPQ, 4),
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"at","value":{"$num":[0.25,"q"]}}
        \\]
        \\
    ,
        &.{.{
            .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
            .to = "(note :at 0.25q :dur 0.5q :key 36 :vel 110)",
        }},
    );
}

test "ops: retime past a neighbour is a remove and an insert at the new index" {
    try expectEdit(
        .{ .retime = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 1 } },
            .to = 3 * TPQ,
        } },
        \\[
        \\{"op":"remove_positional","root":6,"path":[],"index":0},
        \\{"op":"insert_positional","root":6,"path":[],"index":2,"value":{"$form":"note","at":{"$num":[3,"q"]},"dur":{"$num":[0.5,"q"]},"key":36,"vel":110}}
        \\]
        \\
    ,
        &.{
            // The moved node leaves with the comment that led it — the
            // JSON bridge carries no trivia, so a move that has to be a
            // remove and an insert cannot take it along (plan 07's risk).
            .{
                .from = "  ; the downbeat\n  (note :at 0q :dur 0.5q :key 36 :vel 110)\n",
                .to = "",
            },
            .{
                .from = "  (clip :at 4q",
                .to = "  (note :at 3q :dur 0.5q :key 36 :vel 110)\n  (clip :at 4q",
            },
        },
    );
}

test "ops: revalue and ease write a keyframe's two keys" {
    try expectEdit(
        .{ .revalue = .{
            .sel = .{ .lanes = &.{"glow"}, .kinds = .keyframes, .range = .{ 0, 1 } },
            .value = .{ 0.1, 0.2, 0.3, 0 },
            .ncomp = 3,
        } },
        \\[
        \\{"op":"set_keyword","root":7,"path":[0],"key":"value","value":[0.1,0.2,0.3]}
        \\]
        \\
    ,
        &.{.{
            .from = "(keyframe :at 0q :value 0.2 :ease hold)",
            .to = "(keyframe :at 0q :value [0.1 0.2 0.3] :ease hold)",
        }},
    );

    try expectEdit(
        .{ .ease = .{
            .sel = .{ .lanes = &.{"glow"}, .kinds = .keyframes, .range = .{ 0, 1 } },
            .ease = "(spring :damping 0.5)",
        } },
        \\[
        \\{"op":"set_keyword","root":7,"path":[0],"key":"ease","value":{"$form":"spring","damping":0.5}}
        \\]
        \\
    ,
        &.{.{
            .from = "(keyframe :at 0q :value 0.2 :ease hold)",
            .to = "(keyframe :at 0q :value 0.2 :ease (spring :damping 0.5))",
        }},
    );
}

test "ops: resize writes :dur on a note and :repeat on a clip" {
    try expectEdit(
        .{ .resize = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 1 } },
            .dur = TPQ,
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"dur","value":{"$num":[1,"q"]}}
        \\]
        \\
    ,
        &.{.{
            .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
            .to = "(note :at 0q :dur 1q :key 36 :vel 110)",
        }},
    );

    try expectEdit(
        .{ .resize = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .clips },
            .repeat = 3,
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[3],"key":"repeat","value":3}
        \\]
        \\
    ,
        &.{.{
            .from = "(clip :at 4q :phrase fill :repeat 2)",
            .to = "(clip :at 4q :phrase fill :repeat 3)",
        }},
    );
}

test "ops: velocity and transpose write :vel and :key" {
    try expectEdit(
        .{ .velocity = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .keys = &.{36} },
            .vel = 64,
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"vel","value":64},
        \\{"op":"set_keyword","root":6,"path":[2],"key":"vel","value":64}
        \\]
        \\
    ,
        &.{.{
            .from = "  (note :at 0q :dur 0.5q :key 36 :vel 110)\n  (note :at 1q :dur 0.5q :key " ++
                "60 :vel 90)\n  (note :at 2q :dur 0.5q :key 36 :vel 80)",
            .to = "  (note :at 0q :dur 0.5q :key 36 :vel 64)\n  (note :at 1q :dur 0.5q :key 60 " ++
                ":vel 90)\n  (note :at 2q :dur 0.5q :key 36 :vel 64)",
        }},
    );

    try expectEdit(
        .{ .transpose = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 1 } },
            .semitones = 12,
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"key","value":48}
        \\]
        \\
    ,
        &.{.{
            .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
            .to = "(note :at 0q :dur 0.5q :key 48 :vel 110)",
        }},
    );
}

test "ops: a selection that resolves to nothing is edit_range_empty" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retime = .{
            .sel = .{ .lanes = &.{"flash"}, .range = .{ 100 * TPQ, 200 * TPQ } },
            .delta = 1,
        },
    });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    try testing.expect(p.summary.refused);
    try testing.expect(p.findDiag(.edit_range_empty) != null);
}

test "ops: a bound lane has nothing to edit here — edit_target_bound" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retime = .{ .sel = .{ .lanes = &.{"kick"} }, .delta = TPQ },
    });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    const d = p.findDiag(.edit_target_bound).?;
    try testing.expectEqual(fx.doc_().lanes[2].span, d.span);
}

test "ops: split a clip into two windows of one phrase" {
    try expectEdit(
        .{ .split = .{ .sel = .{ .lanes = &.{"flash"}, .kinds = .clips }, .at = 6 * TPQ } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[3],"key":"length","value":{"$num":[2,"q"]}},
        \\{"op":"insert_positional","root":6,"path":[],"index":4,"value":{"$form":"clip","at":{"$num":[6,"q"]},"phrase":{"$sym":"fill"},"repeat":2,"offset":{"$num":[2,"q"]},"length":{"$num":[6,"q"]}}}
        \\]
        \\
    ,
        &.{.{
            .from = "  (clip :at 4q :phrase fill :repeat 2))",
            .to = "  (clip :at 4q :phrase fill :repeat 2 :length 2q)\n  (clip :at 6q :phrase " ++
                "fill :repeat 2 :offset 2q :length 6q))",
        }},
    );
}

test "ops: merge is the inverse — one window, one clip" {
    const want =
        \\(timeline :length 4bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(anchor :id song :kind it :file "impulse-04.it")
        \\
        \\(lane :name flash
        \\  (clip :at 0bar :phrase fill :length 2bar))
        \\(lane :name spare)
        \\
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (note :at 0q :dur 0.25q :key 38 :vel 100)))
        \\
    ;
    try expectPlanOn(
        test_support.clips,
        .{ .merge = .{ .sel = .{ .lanes = &.{"flash"}, .kinds = .clips } } },
        \\[
        \\{"op":"set_keyword","root":4,"path":[0],"key":"length","value":{"$num":[2,"bar"]}},
        \\{"op":"remove_positional","root":4,"path":[],"index":1}
        \\]
        \\
    ,
        want,
    );
}

test "ops: duplicate inserts retimed copies at their sorted indices" {
    try expectEdit(
        .{ .duplicate = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes },
            .delta = 4 * TPQ,
        } },
        \\[
        \\{"op":"insert_positional","root":6,"path":[],"index":4,"value":{"$form":"note","at":{"$num":[1,"bar"]},"dur":{"$num":[0.5,"q"]},"key":36,"vel":110}},
        \\{"op":"insert_positional","root":6,"path":[],"index":5,"value":{"$form":"note","at":{"$num":[5,"q"]},"dur":{"$num":[0.5,"q"]},"key":60,"vel":90}},
        \\{"op":"insert_positional","root":6,"path":[],"index":6,"value":{"$form":"note","at":{"$num":[6,"q"]},"dur":{"$num":[0.5,"q"]},"key":36,"vel":80}}
        \\]
        \\
    ,
        &.{.{
            .from = "  (clip :at 4q :phrase fill :repeat 2))",
            .to = "  (clip :at 4q :phrase fill :repeat 2)\n  (note :at 1bar :dur 0.5q :key 36 " ++
                ":vel 110)\n  (note :at 5q :dur 0.5q :key 60 :vel 90)\n  (note :at 6q :dur 0.5q " ++
                ":key 36 :vel 80))",
        }},
    );
}

test "ops: stretch scales the range and shifts what follows, counting what rounded" {
    // 3/2 over the first two quarter notes: 0q stays, 1q becomes 1.5q,
    // and everything after 2q moves by the growth (one quarter note).
    // The note at 1q has a 0.5q duration, which 3/2 makes 0.75q — exact;
    // the note at 2q is outside the range and only shifts.
    try expectEdit(
        .{ .stretch = .{ .from = 0, .to = 2 * TPQ, .p = 3, .q = 2 } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"dur","value":{"$num":[0.75,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[1],"key":"at","value":{"$num":[1.5,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[1],"key":"dur","value":{"$num":[0.75,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[2],"key":"at","value":{"$num":[3,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[3],"key":"at","value":{"$num":[5,"q"]}},
        \\{"op":"set_keyword","root":7,"path":[1],"key":"at","value":{"$num":[5,"q"]}},
        \\{"op":"set_keyword","root":4,"path":[],"key":"dur","value":{"$num":[17,"q"]}},
        \\{"op":"set_keyword","root":5,"path":[],"key":"at","value":{"$num":[17,"q"]}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
                .to = "(note :at 0q :dur 0.75q :key 36 :vel 110)",
            },
            .{
                .from = "(note :at 1q :dur 0.5q :key 60 :vel 90)",
                .to = "(note :at 1.5q :dur 0.75q :key 60 :vel 90)",
            },
            .{
                .from = "(note :at 2q :dur 0.5q :key 36 :vel 80)",
                .to = "(note :at 3q :dur 0.5q :key 36 :vel 80)",
            },
            .{
                .from = "(clip :at 4q :phrase fill :repeat 2)",
                .to = "(clip :at 5q :phrase fill :repeat 2)",
            },
            .{
                .from = "(keyframe :at 4q :value 0.9 :ease in-cubic)",
                .to = "(keyframe :at 5q :value 0.9 :ease in-cubic)",
            },
            // The section opens before the range and reaches past it, so
            // its onset stays and its window grows by what the stretch
            // put inside it.
            .{
                .from = "(section :name intro :at 0bar :dur 4bar)",
                .to = "(section :name intro :at 0bar :dur 17q)",
            },
            .{
                .from = "(cue :name \"the drop\" :at 4bar)",
                .to = "(cue :name \"the drop\" :at 17q)",
            },
        },
    );
}

test "ops: insert-tempo, musical — one root and nothing moves" {
    try expectEdit(
        .{ .insert_tempo = .{ .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 240 } } } },
        \\[
        \\{"op":"insert_root","index":2,"value":{"$form":"tempo-point","at":{"$num":[1,"bar"]},"qpm":240}}
        \\]
        \\
    ,
        &.{.{
            .from = "(tempo-point :at 0q :qpm 120)\n",
            .to = "(tempo-point :at 0q :qpm 120)\n(tempo-point :at 1bar :qpm 240)\n",
        }},
    );
}

test "ops: insert-tempo, wall-clock — every event after it keeps its seconds" {
    // 120 quarter notes per minute is half a second each, so the cue at
    // 16q sits at 8 seconds. Doubling the tempo at 4q (2 seconds in)
    // makes every quarter after it a quarter second, so 8 seconds is
    // 4q + 24q = 28q — seven bars of [4 4].
    try expectEdit(
        .{ .insert_tempo = .{
            .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 240 } },
            .mode = .wall_clock,
        } },
        \\[
        \\{"op":"set_keyword","root":5,"path":[],"key":"at","value":{"$num":[7,"bar"]}},
        \\{"op":"insert_root","index":2,"value":{"$form":"tempo-point","at":{"$num":[1,"bar"]},"qpm":240}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(tempo-point :at 0q :qpm 120)\n",
                .to = "(tempo-point :at 0q :qpm 120)\n(tempo-point :at 1bar :qpm 240)\n",
            },
            .{
                .from = "(cue :name \"the drop\" :at 4bar)",
                .to = "(cue :name \"the drop\" :at 7bar)",
            },
        },
    );
}

test "ops: insert-meter respells every bar literal the change would move" {
    // [3 4] from bar 1 on. Every `bar` literal after it resolves to a
    // different tick under the new map, so each is re-spelled from the
    // tick it MEANT: the cue at 16q is bar 5 now, the section's four
    // bars are five of them, and the eight-bar length is 32 quarters.
    try expectEdit(
        .{ .insert_meter = .{ .point = .{ .tick = 4 * TPQ, .n = 3, .d = 4 } } },
        \\[
        \\{"op":"set_keyword","root":0,"path":[],"key":"length","value":{"$num":[32,"q"]}},
        \\{"op":"set_keyword","root":4,"path":[],"key":"dur","value":{"$num":[5,"bar"]}},
        \\{"op":"set_keyword","root":5,"path":[],"key":"at","value":{"$num":[5,"bar"]}},
        \\{"op":"insert_root","index":3,"value":{"$form":"meter-point","at":{"$num":[1,"bar"]},"sig":[3,4]}}
        \\]
        \\
    ,
        &.{
            .{ .from = ":length 8bar", .to = ":length 32q" },
            // The new root lands at the anchor's own span start and
            // takes the blank line that separated it, so it reads as its
            // own paragraph (§11.6: an inserted root copies the
            // whitespace run before its neighbour).
            .{
                .from = "\n(anchor :id song",
                .to = "\n(meter-point :at 1bar :sig [3 4])\n\n(anchor :id song",
            },
            .{
                .from = "(section :name intro :at 0bar :dur 4bar)",
                .to = "(section :name intro :at 0bar :dur 5bar)",
            },
            .{
                .from = "(cue :name \"the drop\" :at 4bar)",
                .to = "(cue :name \"the drop\" :at 5bar)",
            },
        },
    );
}

test "ops: insert-tempo in a frames document writes a grid spelling" {
    // A frame-authored document: :fps 25, and the new point sits at 4q
    // — two seconds at 120 qpm, frame 50 exactly, a spelling the
    // document's own map would offer. A tempo point's `:at` is a
    // `grid-position`, which refuses `f` as it refuses `s`, so the
    // plan must write the grid's own `1bar` — and the proof is the
    // reload: the text an accepted plan produces has to load clean.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa,
        \\(timeline :fps 25)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(cue :name "hit" :at 20f)
        \\
    );
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 240 } } },
    });
    defer p.deinit();

    var back = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer back.deinit();
    try testing.expect(std.mem.indexOf(u8, back.text(), ":at 50f") == null);
    try testing.expect(std.mem.indexOf(u8, back.text(), "(tempo-point :at 1bar :qpm 240)") != null);
    // Semantics kept: the new point means tick 4·TPQ in the reloaded
    // document, and the frame-authored cue is exactly where it was.
    try testing.expectEqual(@as(i64, 4 * TPQ), back.doc_().tempo[1].tick);
    try testing.expect(std.mem.indexOf(u8, back.text(), ":at 20f") != null);
}

test "ops: a meter edit in a frames document respells map points grid-freely" {
    // The deeper shape: 2bar under [4 4] at :qpm 300 is 8q = 369 008 640
    // ticks = 1.6 s, frame 40 exactly at :fps 25. An [3 4] point at 1bar
    // moves what `2bar` means, so the tempo point is re-spelled from the
    // tick it MEANT — and that tick's frame spelling, which the after-map
    // would happily write on a position form, must not appear on a map
    // point: grid-position refuses it, and the applied text reloads
    // clean with the point meaning the same tick (`8q` is 369 008 640
    // under any meter). The cue at the same tick MAY take the frame —
    // it is a position form, the unit is legal there.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa,
        \\(timeline :fps 25)
        \\(tempo-point :at 0q :qpm 300)
        \\(tempo-point :at 2bar :qpm 240)
        \\(meter-point :at 0bar :sig [4 4])
        \\(cue :name "drop" :at 10f)
        \\(cue :name "hold" :at 2bar)
        \\
    );
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_meter = .{ .point = .{ .tick = 4 * TPQ, .n = 3, .d = 4 } },
    });
    defer p.deinit();

    var back = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer back.deinit();
    try testing.expect(std.mem.indexOf(u8, back.text(), "(tempo-point :at 40f") == null);
    try testing.expect(
        std.mem.indexOf(u8, back.text(), "(meter-point :at 1bar :sig [3 4])") != null,
    );
    try testing.expect(std.mem.indexOf(u8, back.text(), "(tempo-point :at 8q :qpm 240)") != null);
    // The point keeps the tick it meant; the cue takes the frame.
    try testing.expectEqual(@as(i64, 8 * TPQ), back.doc_().tempo[1].tick);
    try testing.expect(std.mem.indexOf(u8, back.text(), ":at 40f)") != null);
}

test "ops: insert-meter off a bar line is edit_off_bar" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_meter = .{ .point = .{ .tick = 5 * TPQ, .n = 3, .d = 4 } },
    });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    try testing.expect(p.findDiag(.edit_off_bar) != null);
}

test "ops: insert-tempo and insert-meter on a CONDUCTED document are refused" {
    // The final review's I3. The plan used to come back as an
    // `insert_root` of a `(tempo-point …)` against the conducted
    // document's own (empty) table; the splice succeeded, and the reload
    // an edit ends with raised `conductor_conflict` on text nobody asked
    // for. Plan 07's contract is that an accepted plan is applicable, so
    // the planner refuses — with the code the reload would have raised,
    // at the span of the anchor that owns the time.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.conducted);
    defer fx.deinit();

    for ([_]Op.Op{
        .{ .insert_tempo = .{ .point = .{ .tick = 0, .tempo = .{ .qpm = 140 } } } },
        .{ .insert_meter = .{ .point = .{ .tick = 0, .n = 3, .d = 4 } } },
    }) |op| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, op);
        defer p.deinit();

        try testing.expectEqual(@as(usize, 0), p.actions.len);
        try testing.expect(p.summary.refused);
        const d = p.findDiag(.conductor_conflict) orelse return error.NotRefused;
        // Named at the anchor, and naming it: a refusal a host shows has
        // to say which form owns the time.
        try testing.expect(std.mem.indexOf(u8, d.message, "'song'") != null);
        try testing.expect(d.span.end > d.span.start);
    }

    // …and the same operation on a document with no `:conductor` is not
    // refused, so the guard is the conductor's and not the tick's. (At a
    // tick the native map has no point at yet — its own point at 0q
    // would make the same operation THERE `tempo_map_invalid`, which is
    // the other guard and the other test.)
    var free = try test_support.Fixture.init(gpa, test_support.native);
    defer free.deinit();
    var ok = try plan(gpa, free.doc_(), &free.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 140 } } },
    });
    defer ok.deinit();
    try testing.expect(ok.findDiag(.conductor_conflict) == null);
    try testing.expect(!ok.summary.refused);
    try testing.expect(ok.actions.len > 0);
}

test "ops: a stretch that would leave the grid is tick_overflow, not a panic" {
    // `scaleTicks` took its product in `i128` and cast the quotient back
    // with `@intCast` — which panicked for `{"to":9223372036854775807,
    // "p":4294967295}`, a number `--op` accepts like any other. The cast
    // saturates now, and the ratio is refused before an action is
    // written: plan 03 makes a tick past the ceiling a diagnostic and
    // never a wrap.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    for ([_]Op.Stretch{
        .{ .from = 0, .to = std.math.maxInt(i64), .p = std.math.maxInt(u32), .q = 1 },
        .{ .from = 0, .to = 4 * TPQ, .p = std.math.maxInt(u32), .q = 1 },
    }) |x| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .stretch = x });
        defer p.deinit();

        try testing.expectEqual(@as(usize, 0), p.actions.len);
        try testing.expect(p.findDiag(.tick_overflow) != null);
    }

    // The ratio that fits still plans: the guard is the ceiling's.
    var fine = try plan(gpa, fx.doc_(), &fx.tree, .{
        .stretch = .{ .from = 0, .to = 4 * TPQ, .p = 3, .q = 2 },
    });
    defer fine.deinit();
    try testing.expect(fine.findDiag(.tick_overflow) == null);
    try testing.expect(fine.actions.len > 0);
}

test "ops: a stretch whose range is off the grid is refused before it is computed" {
    // The re-review's residual. `span = to -| from` saturated for a
    // `from` of `minInt`, so `grown` stayed under the ceiling and the
    // up-front refusal did not fire; `stretched` then overflowed on
    // `tick - x.from` before the per-target check could run.
    //
    // Two belts, and the test wants both: `Op.offGrid` refuses at the
    // ENTRY (no action is planned, and the arithmetic is never reached),
    // and `stretched` saturates so a defect of the arithmetic is fixed
    // in the arithmetic.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    for ([_]Op.Stretch{
        .{ .from = std.math.minInt(i64), .to = 1, .p = 1, .q = 4_000_000_000 },
        .{ .from = 0, .to = std.math.maxInt(i64), .p = 1, .q = 1 },
        .{ .from = -Grid.MAX_TICK - 1, .to = 0, .p = 1, .q = 1 },
    }) |x| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .stretch = x });
        defer p.deinit();
        try testing.expectEqual(@as(usize, 0), p.actions.len);
        try testing.expect(p.summary.refused);
        try testing.expect(p.findDiag(.tick_overflow) != null);
    }

    // …and the arithmetic on its own, with the entry guard bypassed: a
    // saturating `stretched` ANSWERS for the worst input there is.
    var inexact: u32 = 0;
    const wild: Op.Stretch = .{ .from = std.math.minInt(i64), .to = 1, .p = 1, .q = 4_000_000_000 };
    for ([_]i64{ std.math.minInt(i64), -1, 0, std.math.maxInt(i64) }) |tick| {
        _ = stretched(wild, std.math.maxInt(i64), tick, &inexact);
    }
}

test "ops: a retime whose destination leaves the grid is refused, not written" {
    // The other half of "an accepted plan is applicable" (plan 07). A
    // `delta` of `maxInt` is off the grid and refused at the entry; a
    // delta that is ON the grid can still move a note past the ceiling,
    // and that is caught where the destination becomes text
    // (`Ctx.positionJson`). Before this, both planned an `:at` the
    // document could not load back: `tempura validate` on the applied
    // text said `tick_overflow` three times.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    const sel: Select.Select = .{ .lanes = &.{"flash"}, .kinds = .notes };
    for ([_]Op.Op{
        // Named off the grid: `Op.offGrid`.
        .{ .retime = .{ .sel = sel, .delta = std.math.maxInt(i64) } },
        .{ .retime = .{ .sel = sel, .to = std.math.minInt(i64) } },
        .{ .duplicate = .{ .sel = sel, .delta = std.math.maxInt(i64) } },
        .{ .nudge = .{ .sel = sel, .delta = .{ .ticks = std.math.maxInt(i64) } } },
        .{ .insert_tempo = .{ .point = .{ .tick = Grid.MAX_TICK + 1, .tempo = .{ .qpm = 140 } } } },
        // Computed off the grid: `Ctx.positionJson`. The delta itself is
        // exactly the ceiling, and every note in the fixture sits past
        // tick 0.
        .{ .retime = .{ .sel = sel, .delta = Grid.MAX_TICK } },
    }) |op| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, op);
        defer p.deinit();
        try testing.expectEqual(@as(usize, 0), p.actions.len);
        try testing.expect(p.summary.refused);
        try testing.expect(p.findDiag(.tick_overflow) != null);
    }

    // A delta that lands inside the grid is not refused, so the guard is
    // the ceiling's and not the delta's size.
    var ok = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retime = .{ .sel = sel, .delta = 2 * TPQ },
    });
    defer ok.deinit();
    try testing.expect(ok.findDiag(.tick_overflow) == null);
    try testing.expect(ok.actions.len > 0);
}

test "ops: rename a phrase, and every clip that places it" {
    try expectEdit(
        .{ .rename = .{ .what = .phrase, .from = "fill", .to = "roll" } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[3],"key":"phrase","value":{"$sym":"roll"}},
        \\{"op":"set_keyword","root":9,"path":[],"key":"name","value":{"$sym":"roll"}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(clip :at 4q :phrase fill :repeat 2)",
                .to = "(clip :at 4q :phrase roll :repeat 2)",
            },
            .{ .from = "(phrase :name fill :length 1bar", .to = "(phrase :name roll :length 1bar" },
        },
    );
}

test "ops: rename a lane, and the phrase lane its clips place" {
    try expectEdit(
        .{ .rename = .{ .what = .lane, .from = "flash", .to = "strobe" } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[],"key":"name","value":{"$sym":"strobe"}},
        \\{"op":"set_keyword","root":9,"path":[0],"key":"name","value":{"$sym":"strobe"}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(lane :name flash :target flash",
                .to = "(lane :name strobe :target flash",
            },
            .{ .from = "  (lane :name flash\n", .to = "  (lane :name strobe\n" },
        },
    );
}

test "ops: rename an anchor, and the bound lane that names it" {
    try expectEdit(
        .{ .rename = .{ .what = .anchor, .from = "song", .to = "module" } },
        \\[
        \\{"op":"set_keyword","root":3,"path":[],"key":"id","value":{"$sym":"module"}},
        \\{"op":"set_keyword","root":8,"path":[],"key":"from","value":{"$sym":"module"}}
        \\]
        \\
    ,
        &.{
            .{ .from = "(anchor :id song", .to = "(anchor :id module" },
            .{ .from = ":kind notes :from song", .to = ":kind notes :from module" },
        },
    );
}

test "ops: renaming a target a pacer form declares is edit_readonly_passthrough" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .target, .from = "glow", .to = "halo" },
    });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    const d = p.findDiag(.edit_readonly_passthrough).?;
    try testing.expectEqual(fx.doc_().passthrough[0].span, d.span);
}

test "ops: bind an empty lane, and refuse one that carries content" {
    const want =
        \\(timeline :length 4bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(anchor :id song :kind it :file "impulse-04.it")
        \\
        \\(lane :name flash
        \\  (clip :at 0bar :phrase fill :length 1bar)
        \\  (clip :at 1bar :phrase fill :offset 1bar :length 1bar))
        \\(lane :name spare :from song :channel 5)
        \\
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (note :at 0q :dur 0.25q :key 38 :vel 100)))
        \\
    ;
    try expectPlanOn(
        test_support.clips,
        .{ .bind = .{
            .lane = "spare",
            .anchor = "song",
            .address = .{ .it = .{ .channel = 4, .column = null, .fx = null } },
        } },
        \\[
        \\{"op":"set_keyword","root":5,"path":[],"key":"from","value":{"$sym":"song"}},
        \\{"op":"set_keyword","root":5,"path":[],"key":"channel","value":5}
        \\]
        \\
    ,
        want,
    );

    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.clips);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .bind = .{
        .lane = "flash",
        .anchor = "song",
        .address = .{ .it = .{ .channel = 4, .column = null, .fx = null } },
    } });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    try testing.expect(p.findDiag(.edit_would_duplicate) != null);
}

test "ops: unbind takes the anchor and the address keys off" {
    try expectEdit(
        .{ .unbind = .{ .lane = "kick" } },
        \\[
        \\{"op":"remove_keyword","root":8,"path":[],"key":"from"},
        \\{"op":"remove_keyword","root":8,"path":[],"key":"channel"}
        \\]
        \\
    ,
        &.{.{
            .from = "(lane :name kick :kind notes :from song :channel 3)",
            .to = "(lane :name kick :kind notes)",
        }},
    );
}

test "ops: a move that would sound two notes on one key at once is edit_overlap" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    // The lane's third note is on key 36, as its first is: moving it
    // onto the first would make the overlap the document itself refuses.
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retime = .{
            .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 2 * TPQ, 3 * TPQ } },
            .to = 0,
        },
    });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    const d = p.findDiag(.edit_overlap).?;
    try testing.expectEqual(fx.doc_().lanes[0].notes[0].span, d.span);
}

test "ops: quantize at half strength moves half the way, ties down" {
    // A half-note grid puts a line on 0q and 2q, so the note at 1q is
    // exactly between them: the tie resolves DOWN, and half strength
    // takes it half of that distance.
    try expectEdit(
        .{ .quantize = .{
            .sel = .{ .lanes = &.{"flash"} },
            .grid = .{ .div = 2 },
            .strength = 0.5,
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[1],"key":"at","value":{"$num":[0.5,"q"]}}
        \\]
        \\
    ,
        &.{.{
            .from = "(note :at 1q :dur 0.5q :key 60 :vel 90)",
            .to = "(note :at 0.5q :dur 0.5q :key 60 :vel 90)",
        }},
    );
}

test "ops: quantize with :dur-too moves the end onto the grid as well" {
    const source: [:0]const u8 =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name flash
        \\  (note :at 0.3q :dur 0.4q :key 36))
        \\
    ;
    const want =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name flash
        \\  (note :at 0bar :dur 1q :key 36))
        \\
    ;
    try expectPlanOn(
        source,
        .{ .quantize = .{
            .sel = .{ .lanes = &.{"flash"} },
            .grid = .{ .div = 4 },
            .dur_too = true,
        } },
        \\[
        \\{"op":"set_keyword","root":3,"path":[0],"key":"at","value":{"$num":[0,"bar"]}},
        \\{"op":"set_keyword","root":3,"path":[0],"key":"dur","value":{"$num":[1,"q"]}}
        \\]
        \\
    ,
        want,
    );
}

test "ops: nudge by one step of a grid" {
    try expectEdit(
        .{ .nudge = .{
            .sel = .{ .lanes = &.{"flash"} },
            .delta = .{ .steps = .{ .grid = .{ .div = 16 }, .count = 1 } },
        } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"at","value":{"$num":[0.25,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[1],"key":"at","value":{"$num":[1.25,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[2],"key":"at","value":{"$num":[2.25,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[3],"key":"at","value":{"$num":[4.25,"q"]}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
                .to = "(note :at 0.25q :dur 0.5q :key 36 :vel 110)",
            },
            .{
                .from = "(note :at 1q :dur 0.5q :key 60 :vel 90)",
                .to = "(note :at 1.25q :dur 0.5q :key 60 :vel 90)",
            },
            .{
                .from = "(note :at 2q :dur 0.5q :key 36 :vel 80)",
                .to = "(note :at 2.25q :dur 0.5q :key 36 :vel 80)",
            },
            .{
                .from = "(clip :at 4q :phrase fill :repeat 2)",
                .to = "(clip :at 4.25q :phrase fill :repeat 2)",
            },
        },
    );
}

test "ops: insert a section root after the last one of its head" {
    try expectEdit(
        .{
            .insert = .{
                .what = .{ .section = .{ .name = "outro", .at = 16 * TPQ, .dur = 16 * TPQ } },
            },
        },
        \\[
        \\{"op":"insert_root","index":5,"value":{"$form":"section","name":{"$sym":"outro"},"at":{"$num":[4,"bar"]},"dur":{"$num":[4,"bar"]}}}
        \\]
        \\
    ,
        &.{.{
            .from = "(cue :name \"the drop\" :at 4bar)",
            .to = "(section :name outro :at 4bar :dur 4bar)\n(cue :name \"the drop\" :at 4bar)",
        }},
    );
}

test "ops: insert the other children and the other roots" {
    // A keyframe and a clip into their lanes, and the two roots a
    // document grows by — every arm of the form builder, so no shape is
    // written for the first time by a host.
    try expectEdit(
        .{ .insert = .{ .lane = "glow", .what = .{ .keyframe = .{
            .at = 2 * TPQ,
            .value = .{ 0.5, 0, 0, 0 },
            .ncomp = 1,
            .ease = "in-cubic",
        } } } },
        \\[
        \\{"op":"insert_positional","root":7,"path":[],"index":1,"value":{"$form":"keyframe","at":{"$num":[2,"q"]},"value":0.5,"ease":{"$sym":"in-cubic"}}}
        \\]
        \\
    ,
        &.{.{
            .from = "  (keyframe :at 4q",
            .to = "  (keyframe :at 2q :value 0.5 :ease in-cubic)\n  (keyframe :at 4q",
        }},
    );

    try expectEdit(
        .{ .insert = .{ .lane = "flash", .what = .{ .clip = .{
            .at = 8 * TPQ,
            .phrase = "fill",
            .repeat = 2,
            .offset = 0,
        } } } },
        \\[
        \\{"op":"insert_positional","root":6,"path":[],"index":4,"value":{"$form":"clip","at":{"$num":[2,"bar"]},"phrase":{"$sym":"fill"},"repeat":2,"offset":{"$num":[0,"bar"]}}}
        \\]
        \\
    ,
        &.{.{
            .from = "  (clip :at 4q :phrase fill :repeat 2))",
            .to = "  (clip :at 4q :phrase fill :repeat 2)\n  (clip :at 2bar :phrase fill " ++
                ":repeat 2 :offset 0bar))",
        }},
    );

    try expectEdit(
        .{
            .insert = .{
                .what = .{ .lane = .{ .name = "haze", .kind = .curve, .target = "haze" } },
            },
        },
        \\[
        \\{"op":"insert_root","index":9,"value":{"$form":"lane","name":{"$sym":"haze"},"kind":{"$sym":"curve"},"target":{"$sym":"haze"}}}
        \\]
        \\
    ,
        &.{.{
            .from = "\n(phrase :name fill",
            .to = "\n(lane :name haze :kind curve :target haze)\n\n(phrase :name fill",
        }},
    );

    try expectEdit(
        .{ .insert = .{ .what = .{ .phrase = .{
            .name = "roll",
            .length = 4 * TPQ,
            .lanes = &.{"flash"},
        } } } },
        \\[
        \\{"op":"insert_root","index":10,"value":{"$form":"phrase","name":{"$sym":"roll"},"length":{"$num":[1,"bar"]},"$children":[{"$form":"lane","name":{"$sym":"flash"}}]}}
        \\]
        \\
    ,
        &.{.{
            .from = "\n(target :name glow :arity 1)",
            // A form built from an action's value is PRINTED, and the
            // printer keeps a short one on its line (§11.6's second
            // caveat: a splice does not refold).
            .to = "\n(phrase :name roll :length 1bar (lane :name flash))\n\n(target :name glow " ++
                ":arity 1)",
        }},
    );
}

test "ops: the same document and the same operation give the same plan" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.native);
    defer fx.deinit();

    const op: Op.Op = .{ .quantize = .{
        .sel = .{},
        .grid = .{ .div = 2 },
        .strength = 0.5,
    } };

    var first = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer first.deinit();
    var second = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer second.deinit();

    const a_text = try first.text(gpa);
    defer gpa.free(a_text);
    const b_text = try second.text(gpa);
    defer gpa.free(b_text);
    try testing.expectEqualStrings(a_text, b_text);

    // …and the document it reads is the document it was handed: `plan`
    // is a pure function of the two, and a second reading of the same
    // source still equals the one it walked.
    var again = try test_support.Fixture.init(gpa, test_support.native);
    defer again.deinit();
    try testing.expect(fx.doc_().eql(again.doc_()));
}

test "ops: a whole-lane retime moves every child and touches no structure" {
    // The bug this pins: `apply` runs EVERY removal before ANY insert, so
    // a batch planned one target at a time would remove three children
    // and then insert three at indices that named the untouched
    // document. Planned together, the lane's order never changes and
    // nothing structural happens at all.
    try expectEdit(
        .{ .retime = .{ .sel = .{ .lanes = &.{"flash"} }, .delta = 10 * TPQ } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[0],"key":"at","value":{"$num":[10,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[1],"key":"at","value":{"$num":[11,"q"]}},
        \\{"op":"set_keyword","root":6,"path":[2],"key":"at","value":{"$num":[3,"bar"]}},
        \\{"op":"set_keyword","root":6,"path":[3],"key":"at","value":{"$num":[14,"q"]}}
        \\]
        \\
    ,
        &.{
            .{
                .from = "(note :at 0q :dur 0.5q :key 36 :vel 110)",
                .to = "(note :at 10q :dur 0.5q :key 36 :vel 110)",
            },
            .{
                .from = "(note :at 1q :dur 0.5q :key 60 :vel 90)",
                .to = "(note :at 11q :dur 0.5q :key 60 :vel 90)",
            },
            .{
                .from = "(note :at 2q :dur 0.5q :key 36 :vel 80)",
                .to = "(note :at 3bar :dur 0.5q :key 36 :vel 80)",
            },
            .{
                .from = "(clip :at 4q :phrase fill :repeat 2)",
                .to = "(clip :at 14q :phrase fill :repeat 2)",
            },
        },
    );
}

test "ops: two of four moved backwards past one that stays" {
    // Slots 2 and 3 move to 0.5q and 1.5q. The second still fits where
    // it sits; the first does not, so it alone is removed and inserted —
    // and its index is a slot in the list the removal LEAVES, which is
    // the whole of critical fix 1.
    const want =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(lane :name flash
        \\  (note :at 0q :dur 0.25q :key 36)
        \\  (note :at 0.5q :dur 0.25q :key 40)
        \\  (note :at 1q :dur 0.25q :key 38)
        \\  (note :at 1.5q :dur 0.25q :key 41))
        \\
    ;
    try expectPlanOn(
        test_support.four,
        .{ .retime = .{
            .sel = .{ .lanes = &.{"flash"}, .range = .{ 2 * TPQ, 4 * TPQ } },
            .delta = -3 * @divExact(TPQ, 2),
        } },
        \\[
        \\{"op":"set_keyword","root":3,"path":[3],"key":"at","value":{"$num":[1.5,"q"]}},
        \\{"op":"remove_positional","root":3,"path":[],"index":2},
        \\{"op":"insert_positional","root":3,"path":[],"index":1,"value":{"$form":"note","at":{"$num":[0.5,"q"]},"dur":{"$num":[0.25,"q"]},"key":40}}
        \\]
        \\
    ,
        want,
    );
}

test "ops: a quantize that would stack two notes on one key is edit_overlap" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.crossing);
    defer fx.deinit();

    // A half-note grid puts both notes on tick 0, where they would sound
    // over each other — a collision the plan makes with ITSELF, invisible
    // to a check that only looks at the document as it stands.
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .quantize = .{
        .sel = .{ .lanes = &.{"flash"} },
        .grid = .{ .div = 2 },
    } });
    defer p.deinit();

    try testing.expectEqual(@as(usize, 0), p.actions.len);
    const d = p.findDiag(.edit_overlap).?;
    try testing.expectEqual(fx.doc_().lanes[0].notes[1].span, d.span);
}

test "ops: dur-too lands on an unsorted lane, moved or not" {
    // The lane is not sorted, which is legal. One note stays where it is
    // and takes only the quantized `:dur`; the other moves far enough to
    // be re-inserted, and carries its `:dur` into the rebuilt form —
    // both halves of one override set.
    const want =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(lane :name flash
        \\  (note :at 0bar :dur 1q :key 38)
        \\  (note :at 2q :dur 1q :key 36))
        \\
    ;
    try expectPlanOn(
        test_support.unsorted,
        .{ .quantize = .{
            .sel = .{ .lanes = &.{"flash"} },
            .grid = .{ .div = 4 },
            .dur_too = true,
        } },
        \\[
        \\{"op":"set_keyword","root":3,"path":[0],"key":"dur","value":{"$num":[1,"q"]}},
        \\{"op":"remove_positional","root":3,"path":[],"index":1},
        \\{"op":"insert_positional","root":3,"path":[],"index":0,"value":{"$form":"note","at":{"$num":[0,"bar"]},"dur":{"$num":[1,"q"]},"key":38}}
        \\]
        \\
    ,
        want,
    );
}

test "ops: a conducted document is spelled under its conductor's own meter" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.conducted);
    defer fx.deinit();

    // The file says `[3 4]`, so its bars are three quarter notes: the cue
    // at `1bar` is 3q and three quarters later is bar 2. Under the
    // placeholder a conducted document would otherwise get, the same tick
    // is a bar and a half and spells `6q`.
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try fx.loaded.map.spell(&w, 6 * TPQ);
    try testing.expectEqualStrings("2bar", w.buffered());

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
        .sel = .{ .kinds = .{ .cue = true } },
        .delta = 3 * TPQ,
    } });
    defer p.deinit();

    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    try testing.expect(!applied.diags.hasErrors());
    try testing.expect(std.mem.indexOf(u8, applied.text, "(cue :name \"two\" :at 2bar)") != null);
}

test "ops: stretch counts the positions that rounded, and not its own growth" {
    // A tick that is not divisible by two cannot survive 3/2: one
    // position rounds (half to even, so 1t lands on 2t) and the range's
    // own growth is exact, which is not a position and is not counted.
    const source: [:0]const u8 =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name flash
        \\  (note :at 1t :dur 1t :key 36))
        \\
    ;
    const want =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name flash
        \\  (note :at 2t :dur 1t :key 36))
        \\
    ;
    try expectPlanOn(
        source,
        .{ .stretch = .{ .from = 0, .to = 4 * TPQ, .p = 3, .q = 2 } },
        \\[
        \\{"op":"set_keyword","root":3,"path":[0],"key":"at","value":{"$num":[2,"t"]}}
        \\]
        \\
    ,
        want,
    );

    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .stretch = .{ .from = 0, .to = 4 * TPQ, .p = 3, .q = 2 },
    });
    defer p.deinit();
    try testing.expectEqual(@as(u32, 1), p.summary.inexact);
    try testing.expectEqual(Diag.Severity.warning, p.findDiag(.edit_inexact).?.severity);
}

test "ops: insert a cue, and duplicate one" {
    try expectEdit(
        .{ .insert = .{ .what = .{ .cue = .{ .name = "the lift", .at = 32 * TPQ } } } },
        \\[
        \\{"op":"insert_root","index":6,"value":{"$form":"cue","name":"the lift","at":{"$num":[8,"bar"]}}}
        \\]
        \\
    ,
        &.{.{
            .from = "\n(lane :name flash :target flash",
            .to = "\n(cue :name \"the lift\" :at 8bar)\n\n(lane :name flash :target flash",
        }},
    );

    try expectEdit(
        .{ .duplicate = .{ .sel = .{ .kinds = .{ .cue = true } }, .delta = 16 * TPQ } },
        \\[
        \\{"op":"insert_root","index":6,"value":{"$form":"cue","name":"the drop","at":{"$num":[8,"bar"]}}}
        \\]
        \\
    ,
        &.{.{
            .from = "\n(lane :name flash :target flash",
            .to = "\n(cue :name \"the drop\" :at 8bar)\n\n(lane :name flash :target flash",
        }},
    );
}

test "ops: rename a section, and rename a target no pacer form declares" {
    try expectEdit(
        .{ .rename = .{ .what = .section, .from = "intro", .to = "opening" } },
        \\[
        \\{"op":"set_keyword","root":4,"path":[],"key":"name","value":{"$sym":"opening"}}
        \\]
        \\
    ,
        &.{.{
            .from = "(section :name intro :at 0bar :dur 4bar)",
            .to = "(section :name opening :at 0bar :dur 4bar)",
        }},
    );

    try expectEdit(
        .{ .rename = .{ .what = .target, .from = "flash", .to = "strobe" } },
        \\[
        \\{"op":"set_keyword","root":6,"path":[],"key":"target","value":{"$sym":"strobe"}}
        \\]
        \\
    ,
        &.{.{
            .from = "(lane :name flash :target flash",
            .to = "(lane :name flash :target strobe",
        }},
    );
}

// ---- plan 07's contract, asked of the document an accepted plan leaves ----

/// The one root the plan inserted, as the index it named — or null when
/// the plan appended (no index) or inserted nothing.
fn insertedRootIndex(p: *const Plan.Plan) ?u32 {
    for (p.actions) |a| {
        if (a.kind == .insert_root) return a.slot;
    }
    return null;
}

test "ops: insert-tempo lands at its tick's own place among the points, and the document reloads" {
    // With points at 0q and 8q, a point at 4q used to go in after the
    // LAST `tempo-point` root — after 8q — and the reload said
    // `tempo_map_invalid` of text the operation itself wrote. The place
    // is the chronological one: directly after the last root whose tick
    // is below the new one, which here is root 1.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.spread);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 110 } } },
    });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"insert_root","index":2,"value":{"$form":"tempo-point","at":{"$num":[1,"bar"]},"qpm":110}}
        \\]
        \\
    , actions);

    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    const tempo = re.doc_().tempo;
    try testing.expectEqual(@as(usize, 3), tempo.len);
    try testing.expectEqual(@as(i64, 0), tempo[0].tick);
    try testing.expectEqual(@as(i64, 4 * TPQ), tempo[1].tick);
    try testing.expectEqual(@as(i64, 8 * TPQ), tempo[2].tick);

    // Past every point it goes after the last one — root 2, so index
    // 3 — which is where it always went; the change is only to where a
    // point in the middle lands.
    var late = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 12 * TPQ, .tempo = .{ .qpm = 90 } } },
    });
    defer late.deinit();
    try testing.expectEqual(@as(?u32, 3), insertedRootIndex(&late));
    var re_late = try test_support.Reloaded.init(gpa, fx.source, &late);
    defer re_late.deinit();
    try testing.expectEqual(@as(i64, 12 * TPQ), re_late.doc_().tempo[2].tick);

    // …and the wall-clock mode places the root the same way; what it
    // moves besides are the events after the point, which this document
    // has none of.
    var wall = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{
            .point = .{ .tick = 4 * TPQ, .tempo = .{ .qpm = 110 } },
            .mode = .wall_clock,
        },
    });
    defer wall.deinit();
    try testing.expectEqual(@as(?u32, 2), insertedRootIndex(&wall));
    var re_wall = try test_support.Reloaded.init(gpa, fx.source, &wall);
    defer re_wall.deinit();
    try testing.expectEqual(@as(i64, 4 * TPQ), re_wall.doc_().tempo[1].tick);
}

test "ops: insert-meter lands at its tick's own place among the points, and the document reloads" {
    // 2bar is 8q under the [4 4] before it — a bar line — and lies
    // between the meter points at 0bar and 4bar, roots 3 and 4. The
    // point at 4bar is re-spelled by the same plan (it is bar 6 once two
    // bars of [2 4] precede it), so the reload reads three points in
    // order at 0, 8q and 16q.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.spread);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_meter = .{ .point = .{ .tick = 8 * TPQ, .n = 2, .d = 4 } },
    });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    try testing.expectEqual(@as(?u32, 4), insertedRootIndex(&p));

    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    const meter = re.doc_().meter;
    try testing.expectEqual(@as(usize, 3), meter.len);
    try testing.expectEqual(@as(i64, 0), meter[0].tick);
    try testing.expectEqual(@as(i64, 8 * TPQ), meter[1].tick);
    try testing.expectEqual(@as(u8, 2), meter[1].n);
    try testing.expectEqual(@as(i64, 16 * TPQ), meter[2].tick);
    try testing.expectEqual(@as(u8, 3), meter[2].n);
}

test "ops: a point that precedes every point of its head goes in before the first, and repairs the map" {
    // No point at tick 0 is `tempo_map_invalid` at load. Inserting one
    // is the edit that repairs the document — provided it lands BEFORE
    // the point at 4q, root 1, and not after it.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.initUnchecked(gpa, test_support.late_tempo);
    defer fx.deinit();
    try testing.expectEqual(@as(usize, 1), fx.loaded.diags.count(.tempo_map_invalid));

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 0, .tempo = .{ .qpm = 120 } } },
    });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    try testing.expectEqual(@as(?u32, 1), insertedRootIndex(&p));

    // `Reloaded.init` is the clean-document assertion: the reload has
    // no `tempo_map_invalid` any more.
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqual(@as(usize, 2), re.doc_().tempo.len);
    try testing.expectEqual(@as(i64, 0), re.doc_().tempo[0].tick);
    try testing.expectEqual(@as(i64, 4 * TPQ), re.doc_().tempo[1].tick);
}

test "ops: insert-tempo and insert-meter at a tick a point already holds are refused with the reload's code" {
    // Two points at one tick reload as `tempo_map_invalid` /
    // `meter_map_invalid` ("not after the previous point"), so the plan
    // is refused with that code at the point that is already there —
    // `refuseIfConducted`'s precedent.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.spread);
    defer fx.deinit();

    var tempo = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_tempo = .{ .point = .{ .tick = 8 * TPQ, .tempo = .{ .qpm = 110 } } },
    });
    defer tempo.deinit();
    try testing.expectEqual(@as(usize, 0), tempo.actions.len);
    try testing.expect(tempo.summary.refused);
    const t = tempo.findDiag(.tempo_map_invalid) orelse return error.NotRefused;
    try testing.expectEqual(fx.doc_().tempo[1].span, t.span);

    var meter = try plan(gpa, fx.doc_(), &fx.tree, .{
        .insert_meter = .{ .point = .{ .tick = 16 * TPQ, .n = 2, .d = 4 } },
    });
    defer meter.deinit();
    try testing.expectEqual(@as(usize, 0), meter.actions.len);
    try testing.expect(meter.summary.refused);
    const m = meter.findDiag(.meter_map_invalid) orelse return error.NotRefused;
    try testing.expectEqual(fx.doc_().meter[1].span, m.span);
}

test "ops: a meter or a tempo the map would refuse is refused with the reload's code" {
    // The reader clamped `d` onto 1..64 where the map honours
    // {1 2 4 8 16 32}, and let any finite `:qpm` through, zero and below
    // too: the plan was accepted, and its document reloaded with
    // `meter_map_invalid` / `tempo_map_invalid`. `TimeMap.meterOk` and
    // `TimeMap.tempoOk` are the map's own tests, asked before planning —
    // of the tempo as the document will hold it, an f32.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.spread);
    defer fx.deinit();

    const meters = [_][2]u8{ .{ 3, 3 }, .{ 0, 4 }, .{ 4, 64 }, .{ 65, 4 } };
    for (meters) |sig| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{
            .insert_meter = .{ .point = .{ .tick = 19 * TPQ, .n = sig[0], .d = sig[1] } },
        });
        defer p.deinit();
        try testing.expect(p.summary.refused);
        try testing.expect(p.findDiag(.meter_map_invalid) != null);
    }
    const tempi = [_]f64{ 0, -5, 1e-50 };
    for (tempi) |qpm| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{
            .insert_tempo = .{ .point = .{ .tick = 12 * TPQ, .tempo = .{ .qpm = qpm } } },
        });
        defer p.deinit();
        try testing.expect(p.summary.refused);
        try testing.expect(p.findDiag(.tempo_map_invalid) != null);
    }

    // `{"sig":[0,4]}` reads as the operation asked — no longer clamped
    // onto `[1 4]` — and a component no `u8` holds names no edit.
    var zero = try Op.fromJson(gpa,
        \\{"op":"insert-meter","at":0,"sig":[0,4]}
    );
    defer zero.deinit();
    try testing.expectEqual(@as(u8, 0), zero.op.?.insert_meter.point.n);
    var wide = try Op.fromJson(gpa,
        \\{"op":"insert-meter","at":0,"sig":[4,256]}
    );
    defer wide.deinit();
    try testing.expect(wide.op == null);
}

test "ops: a tempo the manifest would refuse is refused with the reload's code, :us unclamped" {
    // The map honours any positive tempo, so `tempoOk` let `:qpm 2000`
    // and `:qpm 0.5` through, and the plan's document reloaded with the
    // manifest's `sjon_diagnostic` (`qpm-value` is 1..1000). The reader
    // clamped `:us` onto 1..16 777 215, so `:us 0` planned `:us 1` and
    // `:us 20000000` planned the 24-bit ceiling — an edit nobody asked for.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.spread);
    defer fx.deinit();

    // Tick 553 512 960 is 12q, between the fixture's two points and past
    // neither of them.
    const at_12q = "{\"op\":\"insert-tempo\",\"at\":553512960,";
    const refused = [_]struct { json: []const u8, code: Diag.Code }{
        .{ .json = at_12q ++ "\"qpm\":2000}", .code = .sjon_diagnostic },
        .{ .json = at_12q ++ "\"qpm\":1000.5}", .code = .sjon_diagnostic },
        .{ .json = at_12q ++ "\"qpm\":0.5}", .code = .sjon_diagnostic },
        .{ .json = at_12q ++ "\"us\":20000000}", .code = .sjon_diagnostic },
        .{ .json = at_12q ++ "\"us\":0}", .code = .tempo_map_invalid },
    };
    for (refused) |r| {
        var op = try Op.fromJson(gpa, r.json);
        defer op.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, op.op.?);
        defer p.deinit();
        try testing.expect(p.summary.refused);
        try testing.expectEqual(@as(usize, 0), p.actions.len);
        if (p.findDiag(r.code) == null) {
            std.debug.print("not refused with {t}: {s}\n", .{ r.code, r.json });
            return error.NotRefused;
        }
    }

    // …and at the manifest's own ends the plan is accepted, and its
    // document reloads clean (`Reloaded.init` is that assertion).
    const accepted = [_][]const u8{ at_12q ++ "\"qpm\":1000}", at_12q ++ "\"us\":16777215}" };
    for (accepted) |json| {
        var op = try Op.fromJson(gpa, json);
        defer op.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, op.op.?);
        defer p.deinit();
        try testing.expect(!p.summary.refused);
        var back = try test_support.Reloaded.init(gpa, fx.source, &p);
        defer back.deinit();
        try testing.expectEqual(@as(usize, 3), back.doc_().tempo.len);
    }

    // A `:us` no `u32` holds names no edit at all.
    var wide = try Op.fromJson(gpa,
        \\{"op":"insert-tempo","at":0,"us":5000000000}
    );
    defer wide.deinit();
    try testing.expect(wide.op == null);
}

test "ops: a resize that would sound two notes on one key at once is edit_overlap" {
    // Two notes on key 60, end to end. A note made longer than its slot
    // reaches the next one, which is the document's own `note_overlap`
    // on reload — so the plan is refused here, as a move onto the
    // neighbour would be, naming the note in the way.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.adjacent);
    defer fx.deinit();
    const notes = fx.doc_().lanes[0].notes;

    var first = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
        .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ 0, 1 } },
        .dur = 2 * TPQ,
    } });
    defer first.deinit();
    try testing.expectEqual(@as(usize, 0), first.actions.len);
    try testing.expect(first.summary.refused);
    const d = first.findDiag(.edit_overlap) orelse return error.NotRefused;
    try testing.expectEqual(notes[1].span, d.span);

    // Both at once collide with EACH OTHER — a collision the plan makes
    // with itself, which no check against the document as it stands
    // would see.
    var both = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
        .sel = .{ .lanes = &.{"flash"}, .kinds = .notes },
        .dur = 2 * TPQ,
    } });
    defer both.deinit();
    try testing.expectEqual(@as(usize, 0), both.actions.len);
    try testing.expect(both.findDiag(.edit_overlap) != null);

    // The second note has nothing after it: accepted, applied, and the
    // document reloads clean with the length asked for.
    var last = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
        .sel = .{ .lanes = &.{"flash"}, .kinds = .notes, .range = .{ TPQ, 2 * TPQ } },
        .dur = 2 * TPQ,
    } });
    defer last.deinit();
    try testing.expect(!last.summary.refused);
    try testing.expectEqual(@as(usize, 1), last.actions.len);
    var re = try test_support.Reloaded.init(gpa, fx.source, &last);
    defer re.deinit();
    try testing.expectEqual(@as(i64, 2 * TPQ), re.doc_().lanes[0].notes[1].dur);

    // Both made shorter never collide.
    var shorter = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
        .sel = .{ .lanes = &.{"flash"}, .kinds = .notes },
        .dur = @divExact(TPQ, 2),
    } });
    defer shorter.deinit();
    try testing.expect(!shorter.summary.refused);
    try testing.expectEqual(@as(usize, 2), shorter.actions.len);
    var re_short = try test_support.Reloaded.init(gpa, fx.source, &shorter);
    defer re_short.deinit();
    try testing.expectEqual(@as(i64, @divExact(TPQ, 2)), re_short.doc_().lanes[0].notes[0].dur);
    try testing.expectEqual(@as(i64, @divExact(TPQ, 2)), re_short.doc_().lanes[0].notes[1].dur);
}

test "ops: remove a clip whose window does not fit an i64, and the document reloads" {
    // The selection used to overflow computing the clip's window before
    // a single action was planned (`Select.clipWindow`); it is the
    // derivation's saturating window now, so the remove plans, applies
    // and reloads like any other.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.wide_clip);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .remove = .{ .sel = .{ .lanes = &.{"flash"}, .kinds = .clips } },
    });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    try testing.expectEqual(@as(usize, 1), p.actions.len);

    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqual(@as(usize, 0), re.doc_().lanes[0].clips.len);
}

test "ops: a copy of a form holding an infinity is refused, never an action carrying inf" {
    // SJON reads `1e999` as an infinity and the keyframe loads with it.
    // `duplicate` copies the node through `value.form`, whose `{d}` used
    // to print `inf`: the plan was accepted, and `apply` met an action
    // that is not JSON as `unreachable`.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.initUnchecked(gpa,
        \\(timeline :title "inf" :length 1bar)
        \\(lane :name glow :kind curve :target glow
        \\  (keyframe :at 0q :value 1e999))
        \\
    );
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .duplicate = .{
        .sel = .{ .lanes = &.{"glow"}, .kinds = .{ .keyframe = true } },
        .delta = TPQ,
    } });
    defer p.deinit();
    try testing.expect(p.summary.refused);
    try testing.expectEqual(@as(usize, 0), p.actions.len);
    try testing.expect(p.findDiag(.sjon_diagnostic) != null);

    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    try testing.expectEqualStrings(fx.source, applied.text);
}

// ---------------------------------------------------------------------------
// Landmarks: a position written against one moves by its OFFSET
// ---------------------------------------------------------------------------

const exporter = @import("../export/export.zig");
const export_support = @import("../export/test_support.zig");

/// One beat of `[4 4]` — the unit the Tide documents are written in.
const beat = TPQ;

/// The Tide design input, `docs/plans/tide/proposed.sjon`: the document the
/// plan's headline edit is asked about. The caller frees it.
fn tide(gpa: std.mem.Allocator) ![:0]u8 {
    return readRepo(gpa, "docs/plans/tide/proposed.sjon");
}

/// A repo file's bytes, NUL-terminated — the Tide documents under
/// `docs/plans/tide/`, read the way `export/score.zig`'s tests read them.
fn readRepo(gpa: std.mem.Allocator, rel: []const u8) ![:0]u8 {
    const root = @import("build_options").repo_root;
    const path = try std.fs.path.join(gpa, &.{ root, rel });
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(8 << 20));
    defer gpa.free(bytes);
    return gpa.dupeZ(u8, bytes);
}

/// `source` with `from` replaced by `to`. `from` must occur exactly once,
/// so a test cannot quietly pin the wrong one. NUL-terminated, so a test
/// can load the result as a document; the caller frees.
fn with(gpa: std.mem.Allocator, source: []const u8, from: []const u8, to: []const u8) ![:0]u8 {
    const at = std.mem.indexOf(u8, source, from) orelse return error.NoSuchText;
    const rest = source[at + from.len ..];
    if (std.mem.indexOf(u8, rest, from) != null) return error.AmbiguousText;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, source[0..at]);
    try out.appendSlice(gpa, to);
    try out.appendSlice(gpa, rest);
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// Plan `op` over `source`, apply it, pin the document it produces byte
/// for byte, and pin that the document reloads — plan 07's contract, as
/// `expectPlanOn` pins it, for a document too long to spell out twice.
fn expectEdited(source: [:0]const u8, op: Op.Op, want: []const u8) !void {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer p.deinit();
    for (p.diags.items()) |d| std.debug.print("edit: {t}: {s}\n", .{ d.code, d.message });
    try testing.expect(!p.summary.refused);

    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    try testing.expectEqualStrings(want, applied.text);
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqualStrings(want, re.text());
}

/// The plan is a refusal: nothing planned, and `code` said at `span`.
fn expectRefusal(p: *const Plan.Plan, code: Diag.Code, span: Diag.Span) !void {
    try testing.expect(p.summary.refused);
    try testing.expectEqual(@as(usize, 0), p.actions.len);
    const d = p.findDiag(code) orelse {
        for (p.diags.items()) |x| {
            std.debug.print("refused with {t}: {s}\n", .{ x.code, x.message });
        }
        return error.NotRefusedWith;
    };
    try testing.expectEqual(span, d.span);
}

/// A selection of the one section that opens at `at`.
fn sectionAt(at: i64) Select.Select {
    return .{ .kinds = .{ .section = true }, .range = .{ at, at + 1 } };
}

/// A score from its `(transport …)` on, the cue comments left out: the two
/// things that differ between the proposal's export and its absolute twin
/// (the header names the source file; the proposal carries two cues).
fn fromTransport(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const start = std.mem.indexOf(u8, text, "(transport ") orelse return error.NoTransport;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text[start..], '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "; cue ")) continue;
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

test "ops: the Tide cut — chorus to 26b, its fixed end and every dependent left as written" {
    // The plan's own headline: "move one section start from 24b to 26b".
    // One action, the section's `:at`; `:until 52b` is a FIXED endpoint
    // and does not move; `close :until (start chorus)` and everything
    // written on either follow with no text of their own changed.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
        .sel = sectionAt(24 * beat),
        .to = 26 * beat,
    } });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    try testing.expectEqual(@as(usize, 1), p.actions.len);

    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    const want = try with(
        gpa,
        source,
        "(section :name chorus :at 24b :until 52b)",
        "(section :name chorus :at 26q :until 52b)",
    );
    defer gpa.free(want);
    // Byte for byte the source with that one token changed. The token is
    // the printer's `26q`: a literal tick is `map.spell`'s, as slice 1's
    // own print of this document spells `24b` as `6bar`.
    try testing.expectEqualStrings(want, applied.text);

    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    const d = re.doc_();
    try testing.expectEqual(@as(i64, 26 * beat), d.sections[2].at);
    try testing.expectEqual(@as(i64, 26 * beat), d.sections[2].dur);
    try testing.expectEqual(@as(i64, 16 * beat), d.sections[1].at);
    try testing.expectEqual(@as(i64, 10 * beat), d.sections[1].dur);
    try testing.expectEqual(@as(i64, 25 * beat), d.places[0].at);
    // `zoom` is written on `close`, whose start did not move: it opens
    // where it did, and pulls back a beat before the new cut. `shot`'s
    // settle is ON the cut.
    const zoom = d.lanes[4].keyframes;
    try testing.expectEqual(@as(i64, 16 * beat), zoom[0].at);
    try testing.expectEqual(@as(i64, 25 * beat), zoom[1].at);
    try testing.expectEqual(@as(i64, 26 * beat), d.lanes[0].keyframes[1].at);

    // …and that document exports the absolute twin's score, from the
    // transport on: the edit moved the cut and nothing else.
    var ex = try export_support.fromText(gpa, applied.text);
    defer ex.deinit();
    var score = try exporter.exportScore(gpa, &ex.doc, &ex.derived, &.{}, .{});
    defer score.deinit();
    const twin_text = try readRepo(gpa, "docs/plans/tide/expected/alternate.score.sjon");
    defer gpa.free(twin_text);
    const got = try fromTransport(gpa, score.text);
    defer gpa.free(got);
    const twin = try fromTransport(gpa, twin_text);
    defer gpa.free(twin);
    try testing.expectEqualStrings(twin, got);
}

test "ops: a placement written on a landmark moves by its offset, and a written offset stays written" {
    // `(start chorus -1b)` two beats later is `(start chorus 1b)` — the
    // landmark stays named, and the offset keeps the unit it was written
    // in. One beat later it is `(start chorus 0b)`: an offset is never
    // dropped because it reached zero.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const place: Select.Select = .{ .kinds = .{ .place = true } };

    const two_on = try with(
        gpa,
        source,
        "(place :phrase jump :at (start chorus -1b) :repeat 3",
        "(place :phrase jump :at (start chorus 1b) :repeat 3",
    );
    defer gpa.free(two_on);
    try expectEdited(source, .{ .retime = .{ .sel = place, .delta = 2 * beat } }, two_on);

    const zero = try with(
        gpa,
        source,
        "(place :phrase jump :at (start chorus -1b) :repeat 3",
        "(place :phrase jump :at (start chorus 0b) :repeat 3",
    );
    defer gpa.free(zero);
    try expectEdited(source, .{ .retime = .{ .sel = place, .delta = beat } }, zero);

    // …and the offset it already has is no edit at all.
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var same = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{ .sel = place, .delta = 0 } });
    defer same.deinit();
    try testing.expectEqual(@as(usize, 0), same.actions.len);
    try testing.expect(!same.summary.refused);
}

test "ops: a relation with no offset gains one, in beats while that is short and in ticks after" {
    // `shot`'s keyframe sits exactly on `(start chorus)`. A beat back it
    // gains `-1b`; one tick back the beat spelling is
    // `0.0000000216783b`, so the offset is spelled in ticks.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const on_cut: Select.Select = .{
        .lanes = &.{"shot"},
        .kinds = .keyframes,
        .range = .{ 24 * beat, 24 * beat + 1 },
    };
    const line = "(keyframe :at (start chorus) :value 1 :ease hold))";

    const back = try with(
        gpa,
        source,
        line,
        "(keyframe :at (start chorus -1b) :value 1 :ease hold))",
    );
    defer gpa.free(back);
    try expectEdited(source, .{ .retime = .{ .sel = on_cut, .delta = -beat } }, back);

    const tick = try with(
        gpa,
        source,
        line,
        "(keyframe :at (start chorus 1t) :value 1 :ease hold))",
    );
    defer gpa.free(tick);
    try expectEdited(source, .{ .nudge = .{ .sel = on_cut, .delta = .{ .ticks = 1 } } }, tick);
}

test "ops: an offset keeps the unit it was written in" {
    // A `t` offset stays `t` and a `q` offset stays `q`: neither is
    // re-spelled in beats because that is what the document mostly writes.
    const gpa = testing.allocator;
    const tied = test_support.tied;
    const on_cue = 5 * beat + 8;
    const half_back = 7 * beat + beat / 2;
    const keyframes = Select.Kinds{ .keyframe = true };

    const in_ticks = try with(
        gpa,
        tied,
        "(keyframe :at (at-cue hit 8t) :value 3)",
        "(keyframe :at (at-cue hit 11t) :value 3)",
    );
    defer gpa.free(in_ticks);
    try expectEdited(tied, .{ .retime = .{
        .sel = .{ .lanes = &.{"glow"}, .kinds = keyframes, .range = .{ on_cue, on_cue + 1 } },
        .delta = 3,
    } }, in_ticks);

    // Half a quarter before the landmark, a beat later: half a quarter after.
    const in_quarters = try with(
        gpa,
        tied,
        "(keyframe :at (end lift -0.5q) :value 2))",
        "(keyframe :at (end lift 0.5q) :value 2))",
    );
    defer gpa.free(in_quarters);
    try expectEdited(tied, .{ .retime = .{
        .sel = .{ .lanes = &.{"glow"}, .kinds = keyframes, .range = .{ half_back, half_back + 1 } },
        .delta = beat,
    } }, in_quarters);
}

test "ops: an offset that cannot land where the edit puts it is refused with the loader's code, at the offset" {
    const gpa = testing.allocator;
    const keyframes = Select.Kinds{ .keyframe = true };

    // A beat may not leave the meter segment its anchor sits in: the
    // keyframe at `(start a 0.5b)` moves to where its offset would be
    // `1.5b`, from `[3 4]` into `[4 4]`.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.meters);
        defer fx.deinit();
        const at = 2 * beat + beat / 2;
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = .{ .lanes = &.{"glow"}, .kinds = keyframes, .range = .{ at, at + 1 } },
            .delta = beat,
        } });
        defer p.deinit();
        const rel = fx.doc_().lanes[0].keyframes[1].at_rel.?;
        try expectRefusal(&p, .offset_unsupported, rel.offset_span);
        // The loader's own sentence: a beat offset leaving its meter.
        const why = p.findDiag(.offset_unsupported).?.message;
        try testing.expect(std.mem.indexOf(u8, why, "cross a meter change") != null);
    }

    // Past the ceiling: the landmark two ticks under it. An offset the
    // relation GAINS is refused at the relation, one it HAS at the offset.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.far);
        defer fx.deinit();
        const keys = fx.doc_().lanes[0].keyframes;
        for ([_]struct { i64, i64, Diag.Span }{
            .{ keys[0].at, 3, keys[0].at_rel.?.span },
            .{ keys[1].at, 2, keys[1].at_rel.?.offset_span },
        }) |row| {
            var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .nudge = .{
                .sel = .{
                    .lanes = &.{"glow"},
                    .kinds = keyframes,
                    .range = .{ row[0], row[0] + 1 },
                },
                .delta = .{ .ticks = row[1] },
            } });
            defer p.deinit();
            try expectRefusal(&p, .tick_overflow, row[2]);
        }
    }

    // Before tick 0 a `retime` cannot land: its destination is clamped
    // there, so an offset simply grows until the relation lands ON it.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.meters);
        defer fx.deinit();
        const at = 3 * beat / 2;
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = .{ .lanes = &.{"glow"}, .kinds = keyframes, .range = .{ at, at + 1 } },
            .delta = -2 * beat,
        } });
        defer p.deinit();
        try testing.expect(!p.summary.refused);
        var re = try test_support.Reloaded.init(gpa, fx.source, &p);
        defer re.deinit();
        try testing.expectEqual(@as(i64, 0), re.doc_().lanes[0].keyframes[0].at);
        const key = re.doc_().lanes[0].keyframes[0];
        try testing.expectEqual(@as(f64, -2), key.at_rel.?.offset.?.value);
    }
}

test "ops: every way a landing fails is the loader's code, at the offset" {
    // `retime` cannot reach the first and the last — its destination is
    // clamped at 0 and its deltas are whole ticks — so the four are asked
    // of the refusal itself, each on a builder of its own. An offset the
    // plan writes is refused at that offset, whichever way it fails; a
    // relation the plan leaves alone is refused where the loader would.
    const gpa = testing.allocator;
    const rel = doc.Relation{
        .edge = .start,
        .target = "a",
        .offset = .{ .value = -1, .unit = .b },
        .span = .{ .start = 10, .end = 24 },
        .target_span = .{ .start = 17, .end = 18 },
        .offset_span = .{ .start = 19, .end = 21 },
    };
    const cases = [_]struct { Relations.Failure, Diag.Code }{
        .{ .negative, .position_negative },
        .{ .overflow, .tick_overflow },
        .{ .offset_unsupported, .offset_unsupported },
        .{ .not_integer, .position_not_integer },
    };
    const kept = [_]Diag.Span{ rel.span, rel.span, rel.offset_span, rel.offset_span };
    for (cases, kept) |row, loader| {
        try testing.expectEqual(loader, loaderToken(rel, row[0]));
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var ctx: Ctx = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .d = undefined,
        .tree = undefined,
        .map = undefined,
        .loc = undefined,
        .b = undefined,
    };
    for (cases) |row| {
        var b: Plan.Builder = .init(gpa);
        ctx.b = &b;
        try ctx.refuseLanding(row[0], rel, offsetToken(rel));
        var p = try b.finish();
        defer p.deinit();
        try expectRefusal(&p, row[1], rel.offset_span);
        const said = p.diags.items()[0].message;
        try testing.expect(std.mem.indexOf(u8, said, "(start a -1b)") != null);
    }
}

test "ops: moving a landmark is refused when a dependent could not follow it" {
    const gpa = testing.allocator;

    // The section `a` one beat later sits in `[4 4]`; `(start a -0.5b)`
    // would have to reach back into `[3 4]`.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.meters);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = sectionAt(2 * beat),
            .delta = beat,
        } });
        defer p.deinit();
        const offset = fx.doc_().lanes[0].keyframes[0].at_rel.?.offset_span;
        try expectRefusal(&p, .offset_unsupported, offset);
    }

    // The landmark two ticks on carries `(start far 1t)` past the ceiling;
    // one tick on it still lands on the ceiling, and goes through.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.far);
        defer fx.deinit();
        const at = fx.doc_().sections[0].at;
        const until = fx.doc_().lanes[0].keyframes[1].at_rel.?.span;
        for ([_]struct { i64, bool }{ .{ 1, false }, .{ 2, true } }) |row| {
            var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
                .sel = sectionAt(at),
                .delta = row[0],
            } });
            defer p.deinit();
            if (!row[1]) {
                try testing.expect(!p.summary.refused);
                continue;
            }
            try expectRefusal(&p, .tick_overflow, until);
        }
    }

    // …and a landmark the dependents CAN follow moves with no text of
    // theirs changed: `a` one beat earlier keeps both keyframes inside
    // `[3 4]`, with the offsets they were written with.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.meters);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = sectionAt(2 * beat),
            .delta = -beat,
        } });
        defer p.deinit();
        try testing.expect(!p.summary.refused);
        try testing.expectEqual(@as(usize, 1), p.actions.len);
        var applied = try apply.apply(gpa, fx.source, &p);
        defer applied.deinit();
        try testing.expect(
            std.mem.indexOf(u8, applied.text, "(keyframe :at (start a -0.5b) :value 0)") != null,
        );
        try testing.expect(
            std.mem.indexOf(u8, applied.text, "(keyframe :at (start a 0.5b) :value 1)") != null,
        );
        var re = try test_support.Reloaded.init(gpa, fx.source, &p);
        defer re.deinit();
        try testing.expectEqual(@as(i64, beat / 2), re.doc_().lanes[0].keyframes[0].at);
        try testing.expectEqual(@as(i64, 3 * beat / 2), re.doc_().lanes[0].keyframes[1].at);
    }
}

test "ops: resize and retime keep the closing a section was written with" {
    // Three sections, one per closing. A resize moves the END (the start
    // stays) and a retime the START — and in both the key that was
    // written is the key that is written.
    const gpa = testing.allocator;
    const tied = test_support.tied;

    const grown = [_]struct { i64, []const u8, []const u8 }{
        .{ 0, "(section :name verse :at 0b :dur 4b)", "(section :name verse :at 0b :dur 6q)" },
        .{
            4 * beat,
            "(section :name lift :at 4b :until 8b)",
            "(section :name lift :at 4b :until 10q)",
        },
        .{
            6 * beat,
            "(section :name tag :at 6b :until (end lift -1b))",
            "(section :name tag :at 6b :until (end lift 4b))",
        },
    };
    for (grown) |row| {
        const want = try with(gpa, tied, row[1], row[2]);
        defer gpa.free(want);
        try expectEdited(tied, .{ .resize = .{ .sel = sectionAt(row[0]), .dur = 6 * beat } }, want);
    }

    const moved = [_]struct { i64, []const u8, []const u8 }{
        .{ 0, "(section :name verse :at 0b :dur 4b)", "(section :name verse :at 1q :dur 4b)" },
        .{
            4 * beat,
            "(section :name lift :at 4b :until 8b)",
            "(section :name lift :at 5q :until 8b)",
        },
        .{
            6 * beat,
            "(section :name tag :at 6b :until (end lift -1b))",
            "(section :name tag :at 7q :until (end lift -1b))",
        },
    };
    for (moved) |row| {
        const want = try with(gpa, tied, row[1], row[2]);
        defer gpa.free(want);
        try expectEdited(tied, .{ .retime = .{ .sel = sectionAt(row[0]), .delta = beat } }, want);
    }

    // A `:until` section asked for the length it already has is left
    // exactly as it was written — not re-spelled in the printer's unit.
    {
        var fx = try test_support.Fixture.init(gpa, tied);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
            .sel = sectionAt(4 * beat),
            .dur = 4 * beat,
        } });
        defer p.deinit();
        try testing.expectEqual(@as(usize, 0), p.actions.len);
    }
}

test "ops: a section may not be moved, or have its landmark moved, past its end" {
    const gpa = testing.allocator;

    // `lift :at 4b :until 8b` retimed to 9b closes before it opens: the
    // loader's `bounds_reversed`, at the `:until` token where the loader
    // says it — and nothing is planned.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.tied);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = sectionAt(4 * beat),
            .to = 9 * beat,
        } });
        defer p.deinit();
        const text = std.mem.indexOf(u8, test_support.tied, ":until 8b)").? + ":until ".len;
        try expectRefusal(&p, .bounds_reversed, .{
            .start = @intCast(text),
            .end = @intCast(text + 2),
        });
    }

    // The Tide cut run BACKWARDS: chorus to 12b would close `close`,
    // which is written `:until (start chorus)`, before its own 16b — said
    // at that relation.
    {
        const source = try tide(gpa);
        defer gpa.free(source);
        var fx = try test_support.Fixture.init(gpa, source);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{
            .sel = sectionAt(24 * beat),
            .to = 12 * beat,
        } });
        defer p.deinit();
        const until = fx.doc_().sections[1].until.?.relation;
        try expectRefusal(&p, .bounds_reversed, until.span);
        try testing.expect(std.mem.indexOf(u8, p.diags.items()[0].message, "close") != null);
    }

    // A resize cannot get there: a negative length is clamped at 0, so
    // the section closes where it opens and no earlier.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.tied);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{
            .sel = sectionAt(0),
            .dur = -5,
        } });
        defer p.deinit();
        try testing.expect(!p.summary.refused);
        var re = try test_support.Reloaded.init(gpa, fx.source, &p);
        defer re.deinit();
        try testing.expectEqual(@as(i64, 0), re.doc_().sections[0].dur);
    }
}

test "ops: a placement takes a :repeat, has no :dur, and is removed like any root" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const place: Select.Select = .{ .kinds = .{ .place = true } };

    // Two repeats instead of three: the launches are 23b and 31b — the
    // third, 39b, is gone — and nothing else in the text moves.
    const twice = try with(
        gpa,
        source,
        "(place :phrase jump :at (start chorus -1b) :repeat 3",
        "(place :phrase jump :at (start chorus -1b) :repeat 2",
    );
    defer gpa.free(twice);
    try expectEdited(source, .{ .resize = .{ .sel = place, .repeat = 2 } }, twice);
    {
        var ex = try export_support.fromText(gpa, twice);
        defer ex.deinit();
        var score = try exporter.exportScore(gpa, &ex.doc, &ex.derived, &.{}, .{});
        defer score.deinit();
        try testing.expect(
            std.mem.indexOf(u8, score.text, "(trigger :target jumpPacket :at [23b 31b])") != null,
        );
    }

    // The count it already has is no edit; a `dur` is not one it has to give.
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var same = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{ .sel = place, .repeat = 3 } });
    defer same.deinit();
    try testing.expectEqual(@as(usize, 0), same.actions.len);
    try testing.expect(!same.summary.refused);

    var no_dur = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{ .sel = place, .dur = beat } });
    defer no_dur.deinit();
    try expectRefusal(&no_dur, .edit_range_empty, fx.doc_().places[0].span);
    try testing.expect(std.mem.indexOf(u8, no_dur.diags.items()[0].message, ":repeat") != null);

    // …and `remove` takes the root out. Nothing references a placement.
    var gone = try plan(gpa, fx.doc_(), &fx.tree, .{ .remove = .{ .sel = place } });
    defer gone.deinit();
    try testing.expect(!gone.summary.refused);
    try testing.expectEqual(@as(usize, 1), gone.actions.len);
    var re = try test_support.Reloaded.init(gpa, fx.source, &gone);
    defer re.deinit();
    try testing.expectEqual(@as(usize, 0), re.doc_().places.len);
    try testing.expect(std.mem.indexOf(u8, re.text(), "(place ") == null);
    try testing.expect(std.mem.indexOf(u8, re.text(), "(lane :name rest") != null);
}

test "ops: a batch mixes literal and relational targets, and leaves a landmark's dependents as written" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    // `shot` holds one keyframe on a literal and one on the chorus: the
    // first takes a literal, the second an offset, and both land a beat
    // later, each in the slot it had.
    const once = try with(
        gpa,
        source,
        "(lane :name shot :kind curve :target stageLook\n  (keyframe :at 0b :value 0 :ease hold)",
        "(lane :name shot :kind curve :target stageLook\n  (keyframe :at 1q :value 0 :ease hold)",
    );
    defer gpa.free(once);
    const twice = try with(
        gpa,
        once,
        "(keyframe :at (start chorus) :value 1 :ease hold))",
        "(keyframe :at (start chorus 1b) :value 1 :ease hold))",
    );
    defer gpa.free(twice);
    const shot: Select.Select = .{ .lanes = &.{"shot"} };
    try expectEdited(source, .{ .retime = .{ .sel = shot, .delta = beat } }, twice);

    // Everything a beat later: the literal positions move, and a relation
    // whose landmark moved in the same plan keeps the offset it was
    // written with — not one of those is touched. The two on the chorus's
    // END are, because `:until 52b` did not move: their offsets take the
    // beat instead.
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{ .sel = .{}, .delta = beat } });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    // Seven literal positions — two cues, three sections, two keyframes
    // — and two offsets: nine writes, every one of them an `:at`.
    try testing.expectEqual(@as(usize, 9), p.actions.len);
    for (p.actions) |a| {
        try testing.expectEqual(Plan.Kind.set_keyword, a.kind);
        try testing.expect(std.mem.indexOf(u8, a.json, "\"key\":\"at\"") != null);
    }
    var applied = try apply.apply(gpa, fx.source, &p);
    defer applied.deinit();
    for ([_][]const u8{
        "(section :name chorus :at 25q :until 52b)",
        "(cue :id accent :name \"Drum accent\" :at 25q)",
        "(keyframe :at (start chorus) :value 1 :ease hold))",
        "(keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))",
        "(place :phrase jump :at (start chorus -1b) :repeat 3",
        "(section :name close :at 17q :until (start chorus))",
        "(keyframe :at (end chorus -3b) :value 0)",
        "(keyframe :at (end chorus 0b) :value 1 :ease in-out-sine))",
    }) |line| {
        try testing.expect(std.mem.indexOf(u8, applied.text, line) != null);
    }
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    const d = re.doc_();
    try testing.expectEqual(@as(i64, 25 * beat), d.sections[2].at);
    try testing.expectEqual(@as(i64, 27 * beat), d.sections[2].dur);
    try testing.expectEqual(@as(i64, 24 * beat), d.places[0].at);
    try testing.expectEqual(@as(i64, 25 * beat), d.lanes[0].keyframes[1].at);
    // `zoom` follows `close`: its start a beat on, its end two beats
    // before the new cut.
    try testing.expectEqual(@as(i64, 17 * beat), d.lanes[4].keyframes[0].at);
    try testing.expectEqual(@as(i64, 24 * beat), d.lanes[4].keyframes[1].at);
}

test "ops: a comment above an edited form survives the edit" {
    // The `set_keyword` branch: the node keeps its comments.
    const gpa = testing.allocator;
    const tied = test_support.tied;
    const want = try with(
        gpa,
        tied,
        "; the lift\n  (keyframe :at (start lift) :value 1)",
        "; the lift\n  (keyframe :at (start lift 1b) :value 1)",
    );
    defer gpa.free(want);
    try expectEdited(tied, .{ .retime = .{
        .sel = .{ .lanes = &.{"glow"}, .kinds = .keyframes, .range = .{ 4 * beat, 4 * beat + 1 } },
        .delta = beat,
    } }, want);
}

test "ops: both branches of a move write the same relation" {
    // The same offset spelled by the in-place `set_keyword` and by the
    // remove-and-insert rebuild: `(start a 0.5b)` keeps its slot while the
    // child after it sits at 0.5b, and has to be relocated when that child
    // sits at 0.4b. The relation comes out of one writer either way.
    const gpa = testing.allocator;
    const relocated = test_support.relocated;
    const narrower = try with(
        gpa,
        relocated,
        "(keyframe :at 0.5b :value 0))",
        "(keyframe :at 0.4b :value 0))",
    );
    defer gpa.free(narrower);
    const on_landmark = 1 * beat;
    const sel: Select.Select = .{
        .lanes = &.{"mix"},
        .kinds = .keyframes,
        .range = .{ on_landmark, on_landmark + 1 },
    };

    var fx = try test_support.Fixture.init(gpa, narrower);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{ .sel = sel, .to = beat / 2 } });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    // One removal and one insert, and the rebuilt form carries the relation.
    try testing.expectEqual(@as(usize, 2), p.actions.len);
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expect(std.mem.indexOf(u8, actions,
        \\"at":{"$form":"start","$children":[{"$sym":"a"},{"$num":[0.5,"b"]}]}
    ) != null);
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqual(@as(i64, beat / 2), re.doc_().lanes[0].keyframes[1].at);
    try testing.expectEqual(doc.Edge.start, re.doc_().lanes[0].keyframes[1].at_rel.?.edge);

    // …and the other branch lands the same text, with its comment.
    const kept = try with(
        gpa,
        relocated,
        "; on the landmark\n  (keyframe :at (start a 1b) :value 1)",
        "; on the landmark\n  (keyframe :at (start a 0.5b) :value 1)",
    );
    defer gpa.free(kept);
    try expectEdited(relocated, .{ .retime = .{ .sel = sel, .to = beat / 2 } }, kept);
}

test "ops: a stretch moves a relation's offset as a retime does, and refuses a section it would reverse" {
    // The first bar doubled: `a` opens a bar later and its dependents are
    // twice as far from it, each in the unit it was written in.
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\(timeline :title "stretched" :length 8bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(section :name a :at 2b :dur 2b)
        \\
        \\(lane :name glow :kind curve
        \\  (keyframe :at (start a 1b) :value 1))
        \\
        \\(phrase :name riff :length 1bar
        \\  (lane :name lead :kind notes
        \\    (note :at 0b :dur 1b :key 60)))
        \\
        \\(place :phrase riff :at (start a -0.5b) :repeat 1
        \\  (bind :lane lead :target riffNotes))
        \\
    ;
    const section = try with(
        gpa,
        source,
        "(section :name a :at 2b :dur 2b)",
        "(section :name a :at 1bar :dur 1bar)",
    );
    defer gpa.free(section);
    const key = try with(gpa, section, "(start a 1b) :value 1", "(start a 2b) :value 1");
    defer gpa.free(key);
    const place = try with(gpa, key, "(start a -0.5b) :repeat 1", "(start a -1b) :repeat 1");
    defer gpa.free(place);
    try expectEdited(source, .{ .stretch = .{ .from = 0, .to = 4 * beat, .p = 2, .q = 1 } }, place);

    // `tied` under the same stretch: `lift :until 8b` is fixed while `tag`
    // moves after it, so `tag` would close before it opens.
    var fx = try test_support.Fixture.init(gpa, test_support.tied);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{
        .stretch = .{ .from = 0, .to = 2 * beat, .p = 2, .q = 1 },
    });
    defer p.deinit();
    try expectRefusal(&p, .bounds_reversed, fx.doc_().sections[2].until.?.relation.span);
}

test "ops: quantize lands a relation on the grid by its offset" {
    // The keyframe half a quarter before `lift` closes: the nearest
    // quarter line is one before. The one on the cue's eighth tick is
    // nearest the cue itself, and keeps its unit as it lands on it: `0t`.
    const gpa = testing.allocator;
    const tied = test_support.tied;
    const on_cue = try with(gpa, tied, "(at-cue hit 8t) :value 3", "(at-cue hit 0t) :value 3");
    defer gpa.free(on_cue);
    const want = try with(gpa, on_cue, "(end lift -0.5q) :value 2", "(end lift -1q) :value 2");
    defer gpa.free(want);
    try expectEdited(tied, .{ .quantize = .{
        .sel = .{ .lanes = &.{"glow"}, .kinds = .keyframes },
        .grid = .{ .div = 4 },
    } }, want);
}

test "ops: an operation about another kind has nothing to do with placements alone, and skips them in a mix" {
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, test_support.tied);
    defer fx.deinit();
    const place: Select.Select = .{ .kinds = .{ .place = true } };

    const asks = [_]Op.Op{
        .{ .revalue = .{ .sel = place, .value = .{ 1, 0, 0, 0 } } },
        .{ .ease = .{ .sel = place, .ease = "hold" } },
        .{ .velocity = .{ .sel = place, .vel = 64 } },
        .{ .transpose = .{ .sel = place, .semitones = 12 } },
        .{ .split = .{ .sel = place, .at = beat } },
        .{ .merge = .{ .sel = place } },
        .{ .duplicate = .{ .sel = place, .delta = beat } },
        .{ .resize = .{ .sel = place, .dur = beat } },
    };
    for (asks) |op| {
        var p = try plan(gpa, fx.doc_(), &fx.tree, op);
        defer p.deinit();
        try expectRefusal(&p, .edit_range_empty, fx.doc_().places[0].span);
    }

    // Mixed with the keyframes: the same asks act on those and leave the
    // placement alone, as a keyframe is left alone by a `resize :dur`.
    const mixed: Select.Select = .{ .kinds = .{ .place = true, .keyframe = true } };
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .revalue = .{
        .sel = mixed,
        .value = .{ 1, 0, 0, 0 },
    } });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    try testing.expectEqual(@as(usize, 4), p.actions.len);

    var copy = try plan(gpa, fx.doc_(), &fx.tree, .{
        .duplicate = .{ .sel = mixed, .delta = 4 * beat },
    });
    defer copy.deinit();
    try testing.expect(!copy.summary.refused);
    var re = try test_support.Reloaded.init(gpa, fx.source, &copy);
    defer re.deinit();
    try testing.expectEqual(@as(usize, 1), re.doc_().places.len);
    try testing.expectEqual(@as(usize, 8), re.doc_().lanes[0].keyframes.len);

    var points = try plan(gpa, fx.doc_(), &fx.tree, .{ .resize = .{ .sel = mixed, .dur = beat } });
    defer points.deinit();
    try testing.expect(!points.summary.refused);
    try testing.expectEqual(@as(usize, 0), points.actions.len);
}

// ---------------------------------------------------------------------------
// retarget: a relation re-pointed at another landmark, its offset kept
// ---------------------------------------------------------------------------

test "ops: retarget re-points a lane's relations and keeps each offset as written" {
    // `zoom` is written on `close`: its settle on the start, its pullback a
    // beat before the end. Onto `wide` both landmarks change NAME and
    // nothing else — the smallest edit there is, a `replace` of the token
    // — so `(end close -1b)` comes back `(end wide -1b)`.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const zoom: Select.Select = .{ .lanes = &.{"zoom"} };

    const both = try with(
        gpa,
        source,
        "(lane :name zoom :kind curve :target zoom\n  (keyframe :at (start close) :value 1)\n" ++
            "  (keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))",
        "(lane :name zoom :kind curve :target zoom\n  (keyframe :at (start wide) :value 1)\n" ++
            "  (keyframe :at (end wide -1b) :value 2.8 :ease in-out-sine))",
    );
    defer gpa.free(both);
    try expectEdited(source, .{ .retarget = .{ .sel = zoom, .to = "wide" } }, both);

    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{ .sel = zoom, .to = "wide" } });
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"replace","root":13,"path":[0,"at",0],"value":{"$sym":"wide"}},
        \\{"op":"replace","root":13,"path":[1,"at",0],"value":{"$sym":"wide"}}
        \\]
        \\
    , actions);
    try testing.expectEqual(@as(u32, 2), p.summary.replaced);
    try testing.expectEqual(@as(u32, 2), p.summary.targets);
    try testing.expectEqual(@as(usize, 0), p.diags.items().len);
    // The document it leaves reads the new landmarks: the settle on
    // `wide`'s start, the pullback a beat before its end — the offset it
    // was written with.
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    const keys = re.doc_().lanes[4].keyframes;
    try testing.expectEqual(@as(i64, 0), keys[0].at);
    try testing.expectEqual(@as(i64, 15 * beat), keys[1].at);
    try testing.expectEqualStrings("wide", keys[1].at_rel.?.target);
    try testing.expectEqual(@as(f64, -1), keys[1].at_rel.?.offset.?.value);

    // With `"edge":"end"` only the pullback is reached. The settle is a
    // `(start …)`: left alone, neither retargeted nor a literal position.
    const one = try with(
        gpa,
        source,
        "(keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))",
        "(keyframe :at (end wide -1b) :value 2.8 :ease in-out-sine))",
    );
    defer gpa.free(one);
    try expectEdited(source, .{ .retarget = .{ .sel = zoom, .to = "wide", .edge = .end } }, one);
    var only = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = zoom,
        .to = "wide",
        .edge = .end,
    } });
    defer only.deinit();
    try testing.expectEqual(@as(usize, 1), only.actions.len);
    try testing.expectEqual(@as(usize, 0), only.diags.items().len);
}

test "ops: retarget re-points a formula lane's origin inside its expression" {
    // A formula lane has no content targets; naming the lane is the
    // question. `hit-time`'s `(at-cue accent)` becomes `(at-cue call)` with
    // the rest of the lane byte for byte, and `sea-time`'s
    // `(since (start close))` — the second child of a `(+ …)` — keeps the
    // `(+ 17 …)` and a comment written inside the expression.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);

    const cue = try with(
        gpa,
        source,
        ":expr (since (at-cue accent)))",
        ":expr (since (at-cue call)))",
    );
    defer gpa.free(cue);
    const hit_time: Select.Select = .{ .lanes = &.{"hit-time"} };
    try expectEdited(source, .{ .retarget = .{ .sel = hit_time, .to = "call" } }, cue);

    const noted = try with(
        gpa,
        source,
        ":expr (+ 17 (since (start close))))",
        ":expr (+ 17 (since (start close) ; the pullback\n         )))",
    );
    defer gpa.free(noted);
    const moved = try with(
        gpa,
        noted,
        "(start close) ; the pullback",
        "(start chorus) ; the pullback",
    );
    defer gpa.free(moved);
    const sea_time: Select.Select = .{ .lanes = &.{"sea-time"} };
    try expectEdited(noted, .{ .retarget = .{ .sel = sea_time, .to = "chorus" } }, moved);

    var fx = try test_support.Fixture.init(gpa, noted);
    defer fx.deinit();
    const chorus = Op.Retarget{ .sel = sea_time, .to = "chorus" };
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = chorus });
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        "[\n{\"op\":\"replace\",\"root\":12,\"path\":[\"expr\",1,0,0]," ++
            "\"value\":{\"$sym\":\"chorus\"}}\n]\n",
        actions,
    );
    try testing.expectEqual(@as(u32, 1), p.summary.targets);
    try testing.expectEqual(@as(usize, 0), p.diags.items().len);

    // A `range` filters origins by where they resolve: this one is at 16b,
    // so a window that holds the cue and not the section reaches nothing.
    var none = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"sea-time"}, .range = .{ 0, 16 * beat } },
        .to = "chorus",
    } });
    defer none.deinit();
    try expectRefusal(&none, .edit_range_empty, fx.doc_().lanes[3].span);
}

test "ops: retarget reaches a section's :until through kinds, and notes the literal targets" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);

    // `wide` closes where `close` opens; onto the chorus it closes there.
    const closed = try with(
        gpa,
        source,
        "(section :name wide :at 0b :until (start close))",
        "(section :name wide :at 0b :until (start chorus))",
    );
    defer gpa.free(closed);
    const first: Select.Select = .{ .kinds = .{ .section = true }, .range = .{ 0, beat } };
    try expectEdited(source, .{ .retarget = .{ .sel = first, .to = "chorus" } }, closed);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{ .sel = first, .to = "chorus" } });
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        "[\n{\"op\":\"replace\",\"root\":6,\"path\":[\"until\",0]," ++
            "\"value\":{\"$sym\":\"chorus\"}}\n]\n",
        actions,
    );
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqual(@as(i64, 24 * beat), re.doc_().sections[0].dur);

    // `shot` holds one keyframe on a literal and one on the chorus: the
    // first is left alone and COUNTED — a plan note, not a refusal.
    const shot: Select.Select = .{ .lanes = &.{"shot"} };
    var mixed = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{ .sel = shot, .to = "wide" } });
    defer mixed.deinit();
    try testing.expect(!mixed.summary.refused);
    try testing.expectEqual(@as(usize, 1), mixed.actions.len);
    try testing.expectEqual(@as(u32, 2), mixed.summary.targets);
    const notes = mixed.diags.items();
    try testing.expectEqual(@as(usize, 1), notes.len);
    try testing.expectEqual(Diag.Severity.info, notes[0].severity);
    try testing.expectEqual(Diag.Code.edit_range_empty, notes[0].code);
    try testing.expect(std.mem.indexOf(u8, notes[0].message, "1 target") != null);

    // …and when NOTHING was retargeted — the one keyframe in range is the
    // literal — that is `edit_range_empty`, said at the lane.
    var none = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"shot"}, .range = .{ 0, 1 } },
        .to = "wide",
    } });
    defer none.deinit();
    try expectRefusal(&none, .edit_range_empty, fx.doc_().lanes[0].span);
    try testing.expect(std.mem.indexOf(u8, none.diags.items()[0].message, "literally") != null);

    // A lane nothing declares names no origin either.
    var no_lane = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"nope"} },
        .to = "wide",
    } });
    defer no_lane.deinit();
    try expectRefusal(&no_lane, .edit_range_empty, .{ .start = 0, .end = 0 });

    // A relation already naming the landmark is not retargeted: `shot`'s
    // one relation names the chorus, so nothing is reached but the literal
    // keyframe — an empty range, said so.
    var same = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retarget = .{ .sel = shot, .to = "chorus" },
    });
    defer same.deinit();
    try testing.expectEqual(@as(usize, 0), same.actions.len);
    try testing.expect(same.summary.refused);
}

test "ops: retarget to a landmark that is not there is edit_reference_dangling, at the token" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    // No section is named `intake` — said at the landmark token of the
    // first relation the retarget would rewrite, `zoom`'s settle.
    var section = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"zoom"} },
        .to = "intake",
    } });
    defer section.deinit();
    const settle = fx.doc_().lanes[4].keyframes[0].at_rel.?;
    try expectRefusal(&section, .edit_reference_dangling, settle.target_span);
    const said = section.diags.items()[0].message;
    try testing.expect(std.mem.indexOf(u8, said, "no section is named `intake`") != null);
    try testing.expect(std.mem.indexOf(u8, said, "(start close)") != null);
    const token = source[settle.target_span.start..settle.target_span.end];
    try testing.expectEqualStrings("close", token);

    // No cue has the id `intake`; and `wide` is a SECTION, so it is no
    // landmark for an at-cue relation either.
    const hit_time: Select.Select = .{ .lanes = &.{"hit-time"} };
    for ([_][]const u8{ "intake", "wide" }) |name| {
        const ask = Op.Retarget{ .sel = hit_time, .to = name };
        var cue = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = ask });
        defer cue.deinit();
        const accent = fx.doc_().lanes[2].origins[0].from;
        try expectRefusal(&cue, .edit_reference_dangling, accent.target_span);
        try testing.expect(
            std.mem.indexOf(u8, cue.diags.items()[0].message, "no cue has the id") != null,
        );
    }

    // The refusal is the FIRST relation it would rewrite, in document
    // order: `tied`'s glow lane names a section that is there, then a cue
    // that is not.
    var tied = try test_support.Fixture.init(gpa, test_support.tied);
    defer tied.deinit();
    var mixed = try plan(tied.gpa, tied.doc_(), &tied.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"glow"} },
        .to = "verse",
    } });
    defer mixed.deinit();
    const on_cue = tied.doc_().lanes[0].keyframes[2].at_rel.?;
    try expectRefusal(&mixed, .edit_reference_dangling, on_cue.target_span);

    // …and the edge filter narrows the question to the kind that IS
    // there: the two section relations go, and the cue's is not asked.
    var sections = try plan(tied.gpa, tied.doc_(), &tied.tree, .{ .retarget = .{
        .sel = .{ .lanes = &.{"glow"} },
        .to = "verse",
        .edge = .start,
    } });
    defer sections.deinit();
    try testing.expect(!sections.summary.refused);
    try testing.expectEqual(@as(usize, 1), sections.actions.len);

    // The first fact is the one said. With `tied`'s cue written on another
    // cue, everything onto `hit`: `tag`'s closing names a landmark no
    // section declares, and the cue's own relation would close a circle of
    // one. Asked together only the missing landmark is said — the circle
    // follows from asking further, and is not said beside it.
    const cue_on_cue = try with(
        gpa,
        test_support.tied,
        "(cue :id hit :name \"Hit\" :at (start lift 1b))",
        \\(cue :id hit :name "Hit" :at (at-cue ping 1b))
        \\(cue :id ping :name "Ping" :at 3b)
    );
    defer gpa.free(cue_on_cue);
    var chained = try test_support.Fixture.init(gpa, cue_on_cue);
    defer chained.deinit();
    const everything: Select.Select = .{ .kinds = .{ .section = true, .cue = true } };
    var both = try plan(chained.gpa, chained.doc_(), &chained.tree, .{ .retarget = .{
        .sel = everything,
        .to = "hit",
    } });
    defer both.deinit();
    const tags_end = chained.doc_().sections[2].until.?.relation;
    try expectRefusal(&both, .edit_reference_dangling, tags_end.target_span);
    try testing.expectEqual(@as(usize, 1), both.diags.items().len);

    // …and the circle is real: asked of the cue's relation alone, it is
    // the refusal.
    var alone = try plan(chained.gpa, chained.doc_(), &chained.tree, .{ .retarget = .{
        .sel = everything,
        .to = "hit",
        .edge = .at_cue,
    } });
    defer alone.deinit();
    const hit = cueWithId(chained.doc_(), "hit").?;
    const hits_at = chained.doc_().cues[hit].at_rel.?;
    try expectRefusal(&alone, .reference_cycle, hits_at.span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: cue hit → cue hit",
        alone.diags.items()[0].message,
    );
}

test "ops: retarget refuses the rewrite that would put the landmarks on a circle" {
    // `wide` opens where `close` closes, and `close` closes where the
    // chorus opens. Re-pointing `close`'s `:until` at `wide` makes each
    // wait on the other — `close.end` on `wide.start`, `wide.start` on
    // `close.end` — which no resolver can settle first. The loader's own
    // code, and its own path: the loop from the relation that closes it,
    // back round to itself.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const hooked = try with(
        gpa,
        source,
        "(section :name wide :at 0b :until (start close))",
        "(section :name wide :at (end close -16b) :until (start close))",
    );
    defer gpa.free(hooked);
    var fx = try test_support.Fixture.init(gpa, hooked);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = sectionAt(16 * beat),
        .to = "wide",
    } });
    defer p.deinit();
    const until = fx.doc_().sections[1].until.?.relation;
    try expectRefusal(&p, .reference_cycle, until.span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: close.end → wide.start → close.end",
        p.diags.items()[0].message,
    );

    // A relation naming its OWN landmark is a circle of one: `tied`'s
    // `tag` closes a beat before `lift`, and onto itself it would close
    // where it closes.
    var tied = try test_support.Fixture.init(gpa, test_support.tied);
    defer tied.deinit();
    var own = try plan(tied.gpa, tied.doc_(), &tied.tree, .{ .retarget = .{
        .sel = sectionAt(6 * beat),
        .to = "tag",
    } });
    defer own.deinit();
    const tags_end = tied.doc_().sections[2].until.?.relation;
    try expectRefusal(&own, .reference_cycle, tags_end.span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: tag.end → tag.end",
        own.diags.items()[0].message,
    );

    // A section that OPENS on a landmark closes a circle the same way:
    // `tag :at (start lift 2b)` — where it opened — onto itself.
    const opens = try with(
        gpa,
        test_support.tied,
        "(section :name tag :at 6b :until (end lift -1b))",
        "(section :name tag :at (start lift 2b) :until (end lift -1b))",
    );
    defer gpa.free(opens);
    var opened = try test_support.Fixture.init(gpa, opens);
    defer opened.deinit();
    var start = try plan(opened.gpa, opened.doc_(), &opened.tree, .{ .retarget = .{
        .sel = sectionAt(6 * beat),
        .to = "tag",
        .edge = .start,
    } });
    defer start.deinit();
    try expectRefusal(&start, .reference_cycle, opened.doc_().sections[2].at_rel.?.span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: tag.start → tag.start",
        start.diags.items()[0].message,
    );

    // …and so does a cue written on another: `b` is on `c`, `a` a beat
    // before `b`; `b` onto `a` makes each wait on the other.
    const cues: [:0]const u8 =
        \\(timeline :title "cues" :length 2bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(cue :id a :name "A" :at (at-cue b -1b))
        \\(cue :id b :name "B" :at (at-cue c 0b))
        \\(cue :id c :name "C" :at 4b)
        \\
    ;
    var cued = try test_support.Fixture.init(gpa, cues);
    defer cued.deinit();
    var cue = try plan(cued.gpa, cued.doc_(), &cued.tree, .{ .retarget = .{
        .sel = .{ .kinds = .{ .cue = true }, .range = .{ 4 * beat, 4 * beat + 1 } },
        .to = "a",
    } });
    defer cue.deinit();
    try expectRefusal(&cue, .reference_cycle, cued.doc_().cues[1].at_rel.?.span);
    try testing.expectEqualStrings(
        "relations wait on each other in a circle: cue b → cue a → cue b",
        cue.diags.items()[0].message,
    );
}

test "ops: retarget refuses a section it would close before it opens, and a relation off the grid" {
    const gpa = testing.allocator;

    // `tied`: `tag` closes a beat before `lift` ends. Onto `verse` — which
    // closes two beats before `tag` opens — it would close before it
    // opens: the loader's `bounds_reversed`, said at the `:until`, and
    // nothing else.
    {
        var fx = try test_support.Fixture.init(gpa, test_support.tied);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
            .sel = sectionAt(6 * beat),
            .to = "verse",
        } });
        defer p.deinit();
        const until = fx.doc_().sections[2].until.?.relation;
        try expectRefusal(&p, .bounds_reversed, until.span);
        try testing.expect(std.mem.indexOf(u8, p.diags.items()[0].message, "tag") != null);
        try testing.expectEqual(@as(usize, 1), p.diags.items().len);
    }

    // On the design input: `close :until (start chorus)` onto `wide` moves
    // `close`'s end to the start of the piece, and `zoom`'s pullback —
    // left as written, a beat before that end — would open before the
    // timeline. The dependent is refused first, where the loader says it,
    // and the section that would close early is not said beside it.
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    {
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
            .sel = sectionAt(16 * beat),
            .to = "wide",
        } });
        defer p.deinit();
        const kept = fx.doc_().lanes[4].keyframes[1].at_rel.?;
        try expectRefusal(&p, .position_negative, kept.span);
        try testing.expectEqual(@as(usize, 1), p.diags.items().len);
    }

    // …and the launch trigger is `(start chorus -1b)`. Onto `wide` its own
    // written offset would open a beat before the timeline:
    // `position_negative`, naming the relation it would have written.
    var early = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = .{ .kinds = .{ .place = true } },
        .to = "wide",
    } });
    defer early.deinit();
    const rel = fx.doc_().places[0].at_rel.?;
    try expectRefusal(&early, .position_negative, rel.span);
    try testing.expect(
        std.mem.indexOf(u8, early.diags.items()[0].message, "(start wide -1b)") != null,
    );
}

const crossing: [:0]const u8 =
    \\(timeline :title "crossing" :length 4bar)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0bar :sig [3 4])
    \\(meter-point :at 1bar :sig [4 4])
    \\
    \\(section :name a :at 2b :dur 1b)
    \\(section :name c :at 3b :dur 1b)
    \\
    \\(lane :name glow :kind curve
    \\  (keyframe :at (start a -0.5b) :value 0))
    \\
;

test "ops: retarget refuses a beat offset that would leave its meter segment, at the offset" {
    // A beat offset may not leave the meter segment its anchor sits in.
    // `a` opens a beat before `[3 4]` gives way to `[4 4]`, so
    // `(start a -0.5b)` lands inside its own bar; `c` opens ON the change,
    // and the same half-beat back would reach into the bar before. The
    // offset is carried as written, so this is the loader's
    // `offset_unsupported` at the offset token — the token the loader
    // points at.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, crossing);
    defer fx.deinit();
    const glow: Select.Select = .{ .lanes = &.{"glow"} };
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{ .sel = glow, .to = "c" } });
    defer p.deinit();
    const rel = fx.doc_().lanes[0].keyframes[0].at_rel.?;
    try expectRefusal(&p, .offset_unsupported, rel.offset_span);
    try testing.expect(
        std.mem.indexOf(u8, p.diags.items()[0].message, "cross a meter change") != null,
    );
    try testing.expect(std.mem.indexOf(u8, p.diags.items()[0].message, "(start c -0.5b)") != null);

    // Within the bar it goes through: onto a landmark beside `a`, the same
    // half-beat back lands in `[3 4]` as it did.
    const beside = try with(
        gpa,
        crossing,
        "(section :name c :at 3b :dur 1b)",
        "(section :name c :at 2.5b :dur 0.5b)",
    );
    defer gpa.free(beside);
    const landed = try with(gpa, beside, "(start a -0.5b) :value 0", "(start c -0.5b) :value 0");
    defer gpa.free(landed);
    try expectEdited(beside, .{ .retarget = .{ .sel = glow, .to = "c" } }, landed);
}

test "ops: retarget refuses a dependent it would strand, as a move would" {
    // `a` opens a beat before `b`, inside `[3 4]`, and a keyframe sits
    // half a beat before `a`. Re-pointing `a`'s `:at` at `c` — a beat
    // before it is ON the meter change — carries `a` there, and the
    // keyframe written against it would reach into the bar before. The
    // keyframe is left as written, so it is refused where the loader would
    // say it.
    const hooked: [:0]const u8 =
        \\(timeline :title "hooked" :length 4bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 1bar :sig [4 4])
        \\
        \\(section :name a :at (start b -1b) :dur 1b)
        \\(section :name b :at 2b :dur 1b)
        \\(section :name c :at 4b :dur 1b)
        \\
        \\(lane :name glow :kind curve
        \\  (keyframe :at (start a -0.5b) :value 0))
        \\
    ;
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, hooked);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retarget = .{
        .sel = sectionAt(1 * beat),
        .to = "c",
    } });
    defer p.deinit();
    const kept = fx.doc_().lanes[0].keyframes[0].at_rel.?;
    try expectRefusal(&p, .offset_unsupported, kept.offset_span);
    try testing.expect(
        std.mem.indexOf(u8, p.diags.items()[0].message, "(start a -0.5b)") != null,
    );
}

// ---------------------------------------------------------------------------
// The two the relation-aware move left for later: an origin is a relation
// too, and so is a copy's position
// ---------------------------------------------------------------------------

test "ops: a landmark move is refused when an origin it feeds could not follow it" {
    // `(since (start wide 4b))` is four beats after its landmark, inside
    // the `[4 4]` the landmark sits in. A beat OFFSET may not leave its
    // meter segment, so moving `wide` to where those four beats would
    // cross the change strands the origin — the loader's code, at the
    // loader's token, before anything is written. Within the segment it
    // goes through, the origin's text untouched.
    const sea: [:0]const u8 =
        \\(timeline :title "sea" :length 8bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(meter-point :at 2bar :sig [3 4])
        \\
        \\(section :name wide :at 2b :dur 4b)
        \\
        \\(lane :name sea-time :kind formula :target seaBeat
        \\  :expr (since (start wide 4b)))
        \\
    ;
    const gpa = testing.allocator;
    const wide = sectionAt(2 * beat);
    {
        var fx = try test_support.Fixture.init(gpa, sea);
        defer fx.deinit();
        var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{ .sel = wide, .to = 5 * beat } });
        defer p.deinit();
        const origin = fx.doc_().lanes[0].origins[0];
        try expectRefusal(&p, .offset_unsupported, origin.from.offset_span);
        try testing.expect(
            std.mem.indexOf(u8, p.diags.items()[0].message, "(start wide 4b)") != null,
        );

        var near = try plan(gpa, fx.doc_(), &fx.tree, .{
            .retime = .{ .sel = wide, .to = 3 * beat },
        });
        defer near.deinit();
        try testing.expect(!near.summary.refused);
        var re = try test_support.Reloaded.init(gpa, fx.source, &near);
        defer re.deinit();
        try testing.expectEqual(@as(i64, 7 * beat), re.doc_().lanes[0].origins[0].from_tick);
        try testing.expect(std.mem.indexOf(u8, re.text(), "(since (start wide 4b))") != null);
    }

    // Without the offset the origin lands ON its landmark, wherever the
    // landmark goes: nothing to strand.
    const bare = try with(gpa, sea, "(since (start wide 4b))", "(since (start wide))");
    defer gpa.free(bare);
    var fx = try test_support.Fixture.init(gpa, bare);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, .{ .retime = .{ .sel = wide, .to = 5 * beat } });
    defer p.deinit();
    try testing.expect(!p.summary.refused);
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqual(@as(i64, 5 * beat), re.doc_().lanes[0].origins[0].from_tick);
}

test "ops: duplicate keeps a copy's relation, its offset carrying the displacement" {
    // A copy of `(start close)` two beats later is `(start close 2b)` — the
    // SAME landmark, with the offset that is the copy's displacement — and
    // never the literal `18b` a copy used to flatten it to. So the
    // landmark's own later move carries the copies along. (`close` is
    // `[16b, 24b)`: its end is the chorus's start.)
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const zoom: Select.Select = .{ .lanes = &.{"zoom"} };
    const copied = try with(
        gpa,
        source,
        "  (keyframe :at (start close) :value 1)\n" ++
            "  (keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))",
        "  (keyframe :at (start close) :value 1)\n" ++
            "  (keyframe :at (start close 2b) :value 1)\n" ++
            "  (keyframe :at (end close -1b) :value 2.8 :ease in-out-sine)\n" ++
            "  (keyframe :at (end close 1b) :value 2.8 :ease in-out-sine))",
    );
    defer gpa.free(copied);
    try expectEdited(source, .{ .duplicate = .{ .sel = zoom, .delta = 2 * beat } }, copied);

    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    const copy = Op.Duplicate{ .sel = zoom, .delta = 2 * beat };
    var first = try plan(gpa, fx.doc_(), &fx.tree, .{ .duplicate = copy });
    defer first.deinit();
    const actions = try first.text(gpa);
    defer gpa.free(actions);
    try testing.expect(std.mem.indexOf(
        u8,
        actions,
        \\"at":{"$form":"start","$children":[{"$sym":"close"},{"$num":[2,"b"]}]}
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        actions,
        \\"at":{"$form":"end","$children":[{"$sym":"close"},{"$num":[1,"b"]}]}
    ) != null);
    var re = try test_support.Reloaded.init(gpa, fx.source, &first);
    defer re.deinit();
    const keys = re.doc_().lanes[4].keyframes;
    try testing.expectEqual(@as(usize, 4), keys.len);
    try testing.expectEqual(@as(i64, 18 * beat), keys[1].at);
    try testing.expectEqualStrings("close", keys[1].at_rel.?.target);
    try testing.expectEqual(@as(f64, 2), keys[1].at_rel.?.offset.?.value);
    try testing.expectEqual(@as(i64, 25 * beat), keys[3].at);
    try testing.expectEqualStrings("close", keys[3].at_rel.?.target);

    var map = try doc.fromSjon.mapOf(gpa, re.doc_());
    defer map.deinit();
    var cut = try planWith(gpa, re.doc_(), &re.fixture.tree, &map, .{
        .retime = .{ .sel = sectionAt(16 * beat), .delta = beat },
    });
    defer cut.deinit();
    var again = try test_support.Reloaded.init(gpa, re.applied.text, &cut);
    defer again.deinit();
    const after = again.doc_().lanes[4].keyframes;
    try testing.expectEqual(@as(i64, 17 * beat), after[0].at);
    // The copy on `close`'s START went with it, offset and all.
    try testing.expectEqual(@as(i64, 19 * beat), after[1].at);
    // …and the copy on its END stayed where the end did: `close` closes
    // where the chorus opens, which did not move.
    try testing.expectEqual(@as(i64, 25 * beat), after[3].at);

    // A copy that cannot land is refused as the move would be: the
    // keyframe half a beat after `a`, one beat later, would be `1.5b` from
    // `[3 4]` into `[4 4]`.
    var meters = try test_support.Fixture.init(gpa, test_support.meters);
    defer meters.deinit();
    const after_a = 2 * beat + beat / 2;
    var p = try plan(meters.gpa, meters.doc_(), &meters.tree, .{ .duplicate = .{
        .sel = .{
            .lanes = &.{"glow"},
            .kinds = .keyframes,
            .range = .{ after_a, after_a + 1 },
        },
        .delta = beat,
    } });
    defer p.deinit();
    try expectRefusal(
        &p,
        .offset_unsupported,
        meters.doc_().lanes[0].keyframes[1].at_rel.?.offset_span,
    );
}
// ---------------------------------------------------------------------------
// rename: a name, and every reference to it
// ---------------------------------------------------------------------------

/// `source` with each pair replaced in turn — the expected document of an
/// edit that touches one name in several places. Each `from` must occur
/// exactly once in the text it is sought in. The caller frees.
fn withAll(gpa: std.mem.Allocator, source: []const u8, pairs: []const [2][]const u8) ![:0]u8 {
    var text = try gpa.dupeZ(u8, source);
    errdefer gpa.free(text);
    for (pairs) |pair| {
        const next = try with(gpa, text, pair[0], pair[1]);
        gpa.free(text);
        text = next;
    }
    return text;
}

/// Every item of one kind at the tick it was at.
fn expectAts(comptime T: type, xs: []const T, ys: []const T) !void {
    try testing.expectEqual(xs.len, ys.len);
    for (xs, ys) |x, y| try testing.expectEqual(x.at, y.at);
}

/// Two documents resolve tick for tick: every cue, every placement, and
/// every lane's notes, keyframes, clips, events and origins — what a
/// `rename` and a `reorder` must leave alone. Sections are not among them:
/// a `reorder` changes their order, so they are asked by name
/// (`expectSameSections`).
fn expectSameTicks(x: *const doc.Doc, y: *const doc.Doc) !void {
    try testing.expectEqual(x.cues.len, y.cues.len);
    for (x.cues, y.cues) |a, b| try testing.expectEqual(a.at, b.at);
    try testing.expectEqual(x.places.len, y.places.len);
    for (x.places, y.places) |a, b| try testing.expectEqual(a.at, b.at);
    try testing.expectEqual(x.lanes.len, y.lanes.len);
    for (x.lanes, y.lanes) |a, b| {
        try expectAts(doc.Note, a.notes, b.notes);
        try expectAts(doc.Keyframe, a.keyframes, b.keyframes);
        try expectAts(doc.Clip, a.clips, b.clips);
        try expectAts(doc.Event, a.events, b.events);
        try testing.expectEqual(a.origins.len, b.origins.len);
        for (a.origins, b.origins) |p, q| {
            try testing.expectEqual(p.from_tick, q.from_tick);
            try testing.expectEqual(p.until_tick, q.until_tick);
        }
    }
}

/// Two documents hold the same sections, whichever way they are declared:
/// every name at its tick, for as long. Nothing resolves by declaration
/// order, so a `reorder` must come to exactly this.
fn expectSameSections(x: *const doc.Doc, y: *const doc.Doc) !void {
    try testing.expectEqual(x.sections.len, y.sections.len);
    for (x.sections) |a| {
        var found = false;
        for (y.sections) |b| {
            if (!std.mem.eql(u8, a.name, b.name)) continue;
            found = true;
            try testing.expectEqual(a.at, b.at);
            try testing.expectEqual(a.dur, b.dur);
        }
        try testing.expect(found);
    }
}

test "ops: rename a section, and every relation naming it — the Tide five writes, and nothing else" {
    // `close` is named four times — `wide` closes where it opens,
    // `sea-time` counts beats from its start, `zoom` settles on the start
    // and pulls back a beat before its end — and declared once. Onto
    // `intake` those are the five writes: the `:name`, and each landmark
    // TOKEN replaced where the author wrote it, so every offset and every
    // byte around them stands.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const op: Op.Op = .{ .rename = .{ .what = .section, .from = "close", .to = "intake" } };
    const renamed = try withAll(gpa, source, &.{
        .{
            "(section :name wide :at 0b :until (start close))",
            "(section :name wide :at 0b :until (start intake))",
        },
        .{
            "(section :name close :at 16b :until (start chorus))",
            "(section :name intake :at 16b :until (start chorus))",
        },
        .{ ":expr (+ 17 (since (start close))))", ":expr (+ 17 (since (start intake))))" },
        .{
            "  (keyframe :at (start close) :value 1)\n" ++
                "  (keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))",
            "  (keyframe :at (start intake) :value 1)\n" ++
                "  (keyframe :at (end intake -1b) :value 2.8 :ease in-out-sine))",
        },
    });
    defer gpa.free(renamed);
    try expectEdited(source, op, renamed);
    try testing.expect(std.mem.indexOf(u8, renamed, "close") == null);

    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"replace","root":6,"path":["until",0],"value":{"$sym":"intake"}},
        \\{"op":"set_keyword","root":7,"path":[],"key":"name","value":{"$sym":"intake"}},
        \\{"op":"replace","root":12,"path":["expr",1,0,0],"value":{"$sym":"intake"}},
        \\{"op":"replace","root":13,"path":[0,"at",0],"value":{"$sym":"intake"}},
        \\{"op":"replace","root":13,"path":[1,"at",0],"value":{"$sym":"intake"}}
        \\]
        \\
    , actions);
    try testing.expectEqual(@as(u32, 1), p.summary.set);
    try testing.expectEqual(@as(u32, 4), p.summary.replaced);
    try testing.expectEqual(@as(usize, 0), p.diags.items().len);

    // …and the document it leaves resolves exactly as the one it came from.
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try expectSameTicks(fx.doc_(), re.doc_());
    for (fx.doc_().sections, re.doc_().sections) |a, b| {
        try testing.expectEqual(a.at, b.at);
        try testing.expectEqual(a.dur, b.dur);
    }
    try testing.expectEqualStrings("intake", re.doc_().sections[1].name);

    // A name nothing references is the declaration alone: `wide` is named
    // by no relation, so renaming it is one write.
    var alone = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .section, .from = "wide", .to = "broad" },
    });
    defer alone.deinit();
    try testing.expectEqual(@as(usize, 1), alone.actions.len);
    try testing.expectEqual(@as(u32, 1), alone.summary.set);
    try testing.expectEqual(@as(u32, 0), alone.summary.replaced);

    // …and a name no section holds is the refusal it always was.
    var none = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .section, .from = "nope", .to = "intake" },
    });
    defer none.deinit();
    try expectRefusal(&none, .edit_range_empty, .{ .start = 0, .end = 0 });
    try testing.expectEqualStrings(
        "nothing in this document is a section named nope",
        none.diags.items()[0].message,
    );
}

test "ops: rename a cue by its :id, and the origin that names it — never its display :name" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    const op: Op.Op = .{ .rename = .{ .what = .cue, .from = "accent", .to = "downbeat" } };
    const renamed = try withAll(gpa, source, &.{
        .{
            "(cue :id accent :name \"Drum accent\" :at 24b)",
            "(cue :id downbeat :name \"Drum accent\" :at 24b)",
        },
        .{ ":expr (since (at-cue accent)))", ":expr (since (at-cue downbeat)))" },
    });
    defer gpa.free(renamed);
    try expectEdited(source, op, renamed);

    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    var p = try plan(gpa, fx.doc_(), &fx.tree, op);
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"set_keyword","root":5,"path":[],"key":"id","value":{"$sym":"downbeat"}},
        \\{"op":"replace","root":11,"path":["expr",0,0],"value":{"$sym":"downbeat"}}
        \\]
        \\
    , actions);
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try testing.expectEqualStrings("Drum accent", re.doc_().cues[1].name);
    try testing.expectEqualStrings("downbeat", re.doc_().lanes[2].origins[0].from.target);
    try expectSameTicks(fx.doc_(), re.doc_());

    // A cue with no `:id` is a point nothing can name, so its display name
    // is not a name this operation knows.
    var plain = try test_support.Fixture.init(gpa, test_support.native);
    defer plain.deinit();
    var none = try plan(gpa, plain.doc_(), &plain.tree, .{
        .rename = .{ .what = .cue, .from = "the drop", .to = "late" },
    });
    defer none.deinit();
    try expectRefusal(&none, .edit_range_empty, .{ .start = 0, .end = 0 });
    try testing.expectEqualStrings(
        "nothing in this document is a cue named the drop",
        none.diags.items()[0].message,
    );
}

test "ops: rename a lane, a phrase and a target: the (place …) forms follow too" {
    // `launch` is a lane of the phrase `jump`, reached by the one bind that
    // convenes it — the timeline has no lane of the name. Onto `fire` the
    // lane's `:name` and the bind's `:lane` change, and nothing else.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();
    const fire: Op.Op = .{ .rename = .{ .what = .lane, .from = "launch", .to = "fire" } };
    const lane = try withAll(gpa, source, &.{
        .{
            "(lane :name launch :kind events (event :at 0b))",
            "(lane :name fire :kind events (event :at 0b))",
        },
        .{ "(bind :lane launch :target jumpPacket", "(bind :lane fire :target jumpPacket" },
    });
    defer gpa.free(lane);
    try expectEdited(source, fire, lane);
    var fired = try plan(gpa, fx.doc_(), &fx.tree, fire);
    defer fired.deinit();
    const actions = try fired.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"set_keyword","root":16,"path":[0],"key":"name","value":{"$sym":"fire"}},
        \\{"op":"set_keyword","root":17,"path":[0],"key":"lane","value":{"$sym":"fire"}}
        \\]
        \\
    , actions);

    // The phrase, by the placement that convenes it…
    const hop: Op.Op = .{ .rename = .{ .what = .phrase, .from = "jump", .to = "hop" } };
    const phrase = try withAll(gpa, source, &.{
        .{ "(phrase :name jump :length 8b", "(phrase :name hop :length 8b" },
        .{
            "(place :phrase jump :at (start chorus -1b) :repeat 3",
            "(place :phrase hop :at (start chorus -1b) :repeat 3",
        },
    });
    defer gpa.free(phrase);
    try expectEdited(source, hop, phrase);

    // …and the target, by the bind that writes it.
    const leap: Op.Op = .{
        .rename = .{ .what = .target, .from = "jumpPacket", .to = "leapPacket" },
    };
    const target = try with(
        gpa,
        source,
        ":target jumpPacket :output packet",
        ":target leapPacket :output packet",
    );
    defer gpa.free(target);
    try expectEdited(source, leap, target);
    var leapt = try plan(gpa, fx.doc_(), &fx.tree, leap);
    defer leapt.deinit();
    try testing.expectEqual(@as(usize, 1), leapt.actions.len);

    // A target a DECLARED lane and a bind both write: both follow. So do
    // a phrase lane and its bind, and a phrase and its placement
    // (`test_support.binds`).
    var two = try test_support.Fixture.init(gpa, test_support.binds);
    defer two.deinit();
    const thud = try withAll(gpa, test_support.binds, &.{
        .{ "(bind :lane tick :target knock", "(bind :lane tick :target thud" },
        .{
            "(lane :name idle :kind curve :target knock",
            "(lane :name idle :kind curve :target thud",
        },
    });
    defer gpa.free(thud);
    try expectEdited(test_support.binds, .{
        .rename = .{ .what = .target, .from = "knock", .to = "thud" },
    }, thud);
    var both = try plan(gpa, two.doc_(), &two.tree, .{
        .rename = .{ .what = .target, .from = "knock", .to = "thud" },
    });
    defer both.deinit();
    try testing.expectEqual(@as(usize, 2), both.actions.len);
    const tock = try withAll(gpa, test_support.binds, &.{
        .{ "(lane :name tick :kind events", "(lane :name tock :kind events" },
        .{ "(bind :lane tick :target knock", "(bind :lane tock :target knock" },
    });
    defer gpa.free(tock);
    try expectEdited(test_support.binds, .{
        .rename = .{ .what = .lane, .from = "tick", .to = "tock" },
    }, tock);
    const blow = try withAll(gpa, test_support.binds, &.{
        .{ "(phrase :name hit :length 1bar", "(phrase :name blow :length 1bar" },
        .{ "(place :phrase hit :at 0b", "(place :phrase blow :at 0b" },
    });
    defer gpa.free(blow);
    try expectEdited(test_support.binds, .{
        .rename = .{ .what = .phrase, .from = "hit", .to = "blow" },
    }, blow);

    // A timeline lane keeps its clip's convention: the phrase lane of the
    // same name follows it (`test_support.native`, two writes).
    var native = try test_support.Fixture.init(gpa, test_support.native);
    defer native.deinit();
    var strobe = try plan(gpa, native.doc_(), &native.tree, .{
        .rename = .{ .what = .lane, .from = "flash", .to = "strobe" },
    });
    defer strobe.deinit();
    try testing.expectEqual(@as(usize, 2), strobe.actions.len);
}

test "ops: a rename onto a name another form holds is edit_name_taken, at that form" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    // A section's `:name` is the landmark every `(start …)` resolves to.
    var section = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .section, .from = "close", .to = "chorus" },
    });
    defer section.deinit();
    try expectRefusal(&section, .edit_name_taken, fx.doc_().sections[2].span);
    try testing.expectEqualStrings(
        "a section named `chorus` is already declared; a section's :name is the landmark " ++
            "every (start …) and (end …) resolves to, so two of one name would be two landmarks",
        section.diags.items()[0].message,
    );

    // A cue's `:id` is the landmark every `(at-cue …)` resolves to.
    var cue = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .cue, .from = "accent", .to = "call" },
    });
    defer cue.deinit();
    try expectRefusal(&cue, .edit_name_taken, fx.doc_().cues[0].span);

    // One phrase's lanes are a namespace of their own: `launch` may not
    // take its sibling's name.
    const sibling = fx.doc_().phrases[0].lanes[1].span;
    var lane = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .lane, .from = "launch", .to = "return-home" },
    });
    defer lane.deinit();
    try expectRefusal(&lane, .edit_name_taken, sibling);
    try testing.expectEqualStrings(
        "phrase `jump` already has a lane named `return-home`; a phrase lane's name is " ++
            "what its binds resolve by",
        lane.diags.items()[0].message,
    );

    // A timeline lane's name is unique across the timeline's lanes.
    var native = try test_support.Fixture.init(gpa, test_support.native);
    defer native.deinit();
    var timeline = try plan(gpa, native.doc_(), &native.tree, .{
        .rename = .{ .what = .lane, .from = "flash", .to = "glow" },
    });
    defer timeline.deinit();
    try expectRefusal(&timeline, .edit_name_taken, native.doc_().lanes[1].span);
    try testing.expectEqualStrings(
        "a lane named `glow` is already declared; a lane's name is unique across the " ++
            "timeline's lanes",
        timeline.diags.items()[0].message,
    );

    // A phrase's `:name`, an anchor's `:id`, and a section against a
    // pass-through scene — each a cross-ref target, or the name a scene
    // exports under.
    const names: [:0]const u8 =
        \\(timeline :length 4bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(anchor :id song :kind smf :file "x.mid")
        \\(anchor :id tune :kind smf :file "y.mid")
        \\(phrase :name a :length 1bar (lane :name x))
        \\(phrase :name b :length 1bar (lane :name x))
        \\(section :name intro :at 0b :dur 1b)
        \\(scene :name verse :at 1b :dur 1b)
        \\
    ;
    var held = try test_support.Fixture.init(gpa, names);
    defer held.deinit();
    const d = held.doc_();
    const Ask = struct { what: Op.Renamed, from: []const u8, to: []const u8, span: Diag.Span };
    const asks = [_]Ask{
        .{ .what = .phrase, .from = "a", .to = "b", .span = d.phrases[1].span },
        .{ .what = .anchor, .from = "song", .to = "tune", .span = d.anchors[1].span },
        .{ .what = .section, .from = "intro", .to = "verse", .span = d.passthrough[0].span },
    };
    for (asks) |ask| {
        var p = try plan(gpa, d, &held.tree, .{
            .rename = .{ .what = ask.what, .from = ask.from, .to = ask.to },
        });
        defer p.deinit();
        try expectRefusal(&p, .edit_name_taken, ask.span);
    }

    // A lane's `:target` is NOT unique — two lanes may drive one — so a
    // rename onto a name another target holds goes through: `recall`, the
    // pullback's bind, onto `calm`, which the `rest` lane already writes.
    var shared = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .target, .from = "recall", .to = "calm" },
    });
    defer shared.deinit();
    try testing.expectEqual(@as(usize, 1), shared.actions.len);
    try testing.expectEqual(@as(usize, 0), shared.diags.items().len);

    // …and renaming a form to the name it holds is the no-op it always was.
    var same = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .section, .from = "close", .to = "close" },
    });
    defer same.deinit();
    try testing.expectEqual(@as(usize, 5), same.actions.len);
}

// ---------------------------------------------------------------------------
// remove: a landmark that relations still name stays
// ---------------------------------------------------------------------------

test "ops: a landmark relations still name is not removed out from under them" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    // Nine relations name `chorus`. Said at the landmark's own form: the
    // count, then the first of them in document order, each as it is
    // spelled and the form that holds it.
    var gone = try plan(gpa, fx.doc_(), &fx.tree, .{ .remove = .{ .sel = sectionAt(24 * beat) } });
    defer gone.deinit();
    try expectRefusal(&gone, .edit_reference_in_use, fx.doc_().sections[2].span);
    try testing.expectEqualStrings(
        "9 relation(s) still name section `chorus` and would be left pointing at nothing: " ++
            "(start chorus) on section `close`'s :until; (start chorus) on lane `shot`; " ++
            "(start chorus) and (start chorus 4b) on lane `release-view`; and 5 more",
        gone.diags.items()[0].message,
    );

    // A cue: `hit-time`'s origin is the one relation naming `accent`.
    const accent: Select.Select = .{
        .kinds = .{ .cue = true },
        .range = .{ 24 * beat, 24 * beat + 1 },
    };
    var cue = try plan(gpa, fx.doc_(), &fx.tree, .{ .remove = .{ .sel = accent } });
    defer cue.deinit();
    try expectRefusal(&cue, .edit_reference_in_use, fx.doc_().cues[1].span);
    try testing.expectEqualStrings(
        "1 relation(s) still name cue `accent` and would be left pointing at nothing: " ++
            "(at-cue accent) in lane `hit-time`'s expression",
        cue.diags.items()[0].message,
    );

    // A reference whose own form goes in the same plan does not count —
    // and one whose form stays does. `a` closes on `b`, and `glow`'s one
    // keyframe is written on `b`: taking both sections leaves the keyframe.
    var chained = try test_support.Fixture.init(gpa, test_support.chained);
    defer chained.deinit();
    const sections: Select.Select = .{ .kinds = .{ .section = true } };
    var both = try plan(gpa, chained.doc_(), &chained.tree, .{ .remove = .{ .sel = sections } });
    defer both.deinit();
    try expectRefusal(&both, .edit_reference_in_use, chained.doc_().sections[1].span);
    try testing.expectEqualStrings(
        "1 relation(s) still name section `b` and would be left pointing at nothing: " ++
            "(start b) on lane `glow`",
        both.diags.items()[0].message,
    );
    // …with the keyframe in the plan too, nothing is left naming it.
    const everything: Select.Select = .{ .kinds = .{ .section = true, .keyframe = true } };
    var all = try plan(gpa, chained.doc_(), &chained.tree, .{ .remove = .{ .sel = everything } });
    defer all.deinit();
    try testing.expectEqual(@as(usize, 3), all.actions.len);
    var re = try test_support.Reloaded.init(gpa, chained.source, &all);
    defer re.deinit();
    try testing.expectEqual(@as(usize, 0), re.doc_().sections.len);
    try testing.expectEqual(@as(usize, 0), re.doc_().lanes[0].keyframes.len);

    // …and where that section is the only thing naming the other, the two
    // go together with nothing left behind to say: the same ask, on the
    // document without the keyframe.
    const pair = try with(
        gpa,
        test_support.chained,
        " :kind curve\n  (keyframe :at (start b) :value 1))\n",
        " :kind curve)\n",
    );
    defer gpa.free(pair);
    var alone = try test_support.Fixture.init(gpa, pair);
    defer alone.deinit();
    var together = try plan(gpa, alone.doc_(), &alone.tree, .{ .remove = .{ .sel = sections } });
    defer together.deinit();
    try testing.expect(!together.summary.refused);
    try testing.expectEqual(@as(usize, 0), together.diags.items().len);
    var both_gone = try test_support.Reloaded.init(gpa, pair, &together);
    defer both_gone.deinit();
    try testing.expectEqual(@as(usize, 0), both_gone.doc_().sections.len);

    // A cue with no `:id`, and a section nothing names, go as they always did.
    var native = try test_support.Fixture.init(gpa, test_support.native);
    defer native.deinit();
    var free = try plan(gpa, native.doc_(), &native.tree, .{ .remove = .{ .sel = .{} } });
    defer free.deinit();
    try testing.expect(!free.summary.refused);
    var plain = try test_support.Reloaded.init(gpa, native.source, &free);
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 0), plain.doc_().cues.len);
    try testing.expectEqual(@as(usize, 0), plain.doc_().sections.len);

    // …and once `retarget` has moved every reference away, the landmark is
    // removable — planned over the document each edit left, as a host does.
    // One retarget takes `zoom`'s keyframes and `sea-time`'s origin onto
    // the chorus; a second takes `wide`'s `:until` there.
    const dependents: Select.Select = .{ .lanes = &.{ "zoom", "sea-time" } };
    var moved = try plan(gpa, fx.doc_(), &fx.tree, .{
        .retarget = .{ .sel = dependents, .to = "chorus" },
    });
    defer moved.deinit();
    try testing.expectEqual(@as(usize, 3), moved.actions.len);
    var first = try test_support.Reloaded.init(gpa, fx.source, &moved);
    defer first.deinit();
    const opening: Select.Select = .{ .kinds = .{ .section = true }, .range = .{ 0, 1 } };
    var until = try plan(gpa, first.doc_(), &first.fixture.tree, .{
        .retarget = .{ .sel = opening, .to = "chorus" },
    });
    defer until.deinit();
    try testing.expectEqual(@as(usize, 1), until.actions.len);
    var second = try test_support.Reloaded.init(gpa, first.applied.text, &until);
    defer second.deinit();
    var clear = try plan(gpa, second.doc_(), &second.fixture.tree, .{
        .remove = .{ .sel = sectionAt(16 * beat) },
    });
    defer clear.deinit();
    try testing.expect(!clear.summary.refused);
    try testing.expectEqual(@as(usize, 1), clear.actions.len);
    var last = try test_support.Reloaded.init(gpa, second.applied.text, &clear);
    defer last.deinit();
    try testing.expectEqual(@as(usize, 2), last.doc_().sections.len);
    try testing.expectEqualStrings("chorus", last.doc_().sections[1].name);
}

// ---------------------------------------------------------------------------
// reorder: a declaration moved, and every value kept
// ---------------------------------------------------------------------------

/// A section carrying comments — one on the line above it, one inside it —
/// the two places a move cannot carry.
const commented: [:0]const u8 =
    \\(timeline :title "noted" :length 4bar)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0bar :sig [4 4])
    \\
    \\; where it opens
    \\(section :name a :at 0b
    \\  ; and how long
    \\  :dur 1b)
    \\
    \\(section :name b :at 1b :dur 1b)
    \\
;

test "ops: reorder moves a section's declaration, and touches nothing else" {
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    // `close` after `chorus`: the declarations read wide, chorus, close.
    // The moved root stands where the lane after them did, so it takes the
    // run that led THAT root — the blank line — and the single newline
    // that led it leaves with the removal (`apply`'s two forest actions:
    // SJON's `remove_root` and `insert_root`).
    const after: Op.Op = .{ .reorder = .{ .what = .section, .name = "close", .after = "chorus" } };
    const moved = try withAll(gpa, source, &.{.{
        "(section :name close :at 16b :until (start chorus))\n" ++
            "(section :name chorus :at 24b :until 52b)\n\n(lane :name shot",
        "(section :name chorus :at 24b :until 52b)\n\n" ++
            "(section :name close :at 16b :until (start chorus))\n\n(lane :name shot",
    }});
    defer gpa.free(moved);
    try expectEdited(source, after, moved);
    var p = try plan(gpa, fx.doc_(), &fx.tree, after);
    defer p.deinit();
    const actions = try p.text(gpa);
    defer gpa.free(actions);
    try testing.expectEqualStrings(
        \\[
        \\{"op":"remove_root","index":7},
        \\{"op":"insert_root","index":8,"value":{"$form":"section","name":{"$sym":"close"},"at":{"$num":[16,"b"]},"until":{"$form":"start","$children":[{"$sym":"chorus"}]}}}
        \\]
        \\
    , actions);
    try testing.expectEqual(@as(usize, 0), p.diags.items().len);
    var re = try test_support.Reloaded.init(gpa, fx.source, &p);
    defer re.deinit();
    try expectSameTicks(fx.doc_(), re.doc_());
    try expectSameSections(fx.doc_(), re.doc_());

    // `wide` before `close`, on the document that left: it goes between
    // the two, and the others keep their order.
    const before: Op.Op = .{ .reorder = .{ .what = .section, .name = "wide", .before = "close" } };
    const between = try withAll(gpa, moved, &.{.{
        "(section :name wide :at 0b :until (start close))\n" ++
            "(section :name chorus :at 24b :until 52b)\n\n(section :name close",
        "(section :name chorus :at 24b :until 52b)\n\n" ++
            "(section :name wide :at 0b :until (start close))\n\n(section :name close",
    }});
    defer gpa.free(between);
    try expectEdited(moved, before, between);

    // Backwards — the index computed in the list the removal leaves, as
    // forwards is: `close` behind `wide` again, and the document is the
    // proposal byte for byte.
    const back: Op.Op = .{ .reorder = .{ .what = .section, .name = "close", .after = "wide" } };
    try expectEdited(moved, back, source);

    // …and `chorus` to the head of the declarations: the two after it
    // still close on a name declared below, as a forward reference may.
    const head: Op.Op = .{ .reorder = .{ .what = .section, .name = "chorus", .before = "wide" } };
    const led = try withAll(gpa, source, &.{.{
        "(section :name wide :at 0b :until (start close))\n" ++
            "(section :name close :at 16b :until (start chorus))\n" ++
            "(section :name chorus :at 24b :until 52b)\n\n(lane :name shot",
        "(section :name chorus :at 24b :until 52b)\n" ++
            "(section :name wide :at 0b :until (start close))\n" ++
            "(section :name close :at 16b :until (start chorus))\n\n(lane :name shot",
    }});
    defer gpa.free(led);
    try expectEdited(source, head, led);

    // Already there — either side — is no edit; a name no section holds is
    // said as a rename says it.
    const stays = [_]Op.Reorder{
        .{ .what = .section, .name = "close", .before = "chorus" },
        .{ .what = .section, .name = "close", .after = "wide" },
        .{ .what = .section, .name = "chorus", .after = "chorus" },
    };
    for (stays) |ask| {
        var same = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = ask });
        defer same.deinit();
        const span = fx.doc_().sections[if (std.mem.eql(u8, ask.name, "chorus")) 2 else 1].span;
        try expectRefusal(&same, .edit_range_empty, span);
        try testing.expectEqualStrings("it is already there", same.diags.items()[0].message);
    }
    const unknown = [_]Op.Reorder{
        .{ .what = .section, .name = "nope", .after = "chorus" },
        .{ .what = .section, .name = "close", .after = "nope" },
    };
    for (unknown) |ask| {
        var none = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = ask });
        defer none.deinit();
        try expectRefusal(&none, .edit_range_empty, .{ .start = 0, .end = 0 });
        try testing.expectEqualStrings(
            "nothing in this document is a section named nope",
            none.diags.items()[0].message,
        );
    }
}

test "ops: reorder says the comment it cannot carry — edit_trivia_lost, a warning" {
    // A root moves as its VALUE, which carries no comments, and the run
    // that leads it goes with the removal: both comments are lost, said
    // once at the moved root, and the move goes through. `b` is the last
    // root, so what was `a` is appended behind it.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, commented);
    defer fx.deinit();
    const ask: Op.Op = .{ .reorder = .{ .what = .section, .name = "a", .after = "b" } };
    var gone = try plan(gpa, fx.doc_(), &fx.tree, ask);
    defer gone.deinit();
    try testing.expect(!gone.summary.refused);
    try testing.expectEqual(@as(usize, 2), gone.actions.len);
    try testing.expectEqual(@as(usize, 1), gone.diags.items().len);
    const note = gone.diags.items()[0];
    try testing.expectEqual(.edit_trivia_lost, note.code);
    try testing.expectEqual(.warning, note.severity);
    try testing.expectEqual(fx.doc_().sections[0].span, note.span);
    try testing.expectEqualStrings(
        "(section :name a) moves as its value, which carries no comment: one inside it, " ++
            "or on the lines that lead it, is lost",
        note.message,
    );
    var re = try test_support.Reloaded.init(gpa, fx.source, &gone);
    defer re.deinit();
    try testing.expectEqualStrings(
        \\(timeline :title "noted" :length 4bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(section :name b :at 1b :dur 1b)
        \\
        \\(section :name a :at 0b :dur 1b)
        \\
    , re.text());
    try testing.expectEqual(@as(i64, 0), re.doc_().sections[1].at);
    try testing.expectEqual(@as(i64, beat), re.doc_().sections[1].dur);

    // …and a root with no comment in it or above it moves without a word.
    const bare = try withAll(gpa, commented, &.{
        .{ "  ; and how long\n", "" },
        .{ "; where it opens\n", "" },
    });
    defer gpa.free(bare);
    var plain = try test_support.Fixture.init(gpa, bare);
    defer plain.deinit();
    var quiet = try plan(gpa, plain.doc_(), &plain.tree, ask);
    defer quiet.deinit();
    try testing.expectEqual(@as(usize, 0), quiet.diags.items().len);
}

/// Three sections and a comment leading the middle one — the place a moved
/// root can come to stand under.
const led_by_comment: [:0]const u8 =
    \\(timeline :title "led" :length 4bar)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0bar :sig [4 4])
    \\
    \\(section :name a :at 0b :dur 1b)
    \\
    \\; where it opens
    \\(section :name b :at 1b :dur 1b)
    \\
    \\(section :name c :at 3b :dur 1b)
    \\
;

test "ops: reorder says the comment the moved root comes to stand under" {
    // The other side of the splice: a root lands AFTER the run that led the
    // one it stands in front of — the pivot for `before`, the root after it
    // for `after` — and that run is handed to it. A comment there comes to
    // introduce the moved declaration instead of its own: the same warning,
    // at the moved root, and the move goes through.
    const gpa = testing.allocator;
    var fx = try test_support.Fixture.init(gpa, led_by_comment);
    defer fx.deinit();
    const asks = [_]Op.Reorder{
        .{ .what = .section, .name = "c", .before = "b" },
        .{ .what = .section, .name = "c", .after = "a" },
    };
    for (asks) |ask| {
        var moved = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = ask });
        defer moved.deinit();
        try testing.expect(!moved.summary.refused);
        try testing.expectEqual(@as(usize, 2), moved.actions.len);
        try testing.expectEqual(@as(usize, 1), moved.diags.items().len);
        const note = moved.diags.items()[0];
        try testing.expectEqual(.edit_trivia_lost, note.code);
        try testing.expectEqual(.warning, note.severity);
        try testing.expectEqual(fx.doc_().sections[2].span, note.span);
        try testing.expectEqualStrings(
            "(section :name c) comes to stand under the comment that led (section :name b): " ++
                "a moved root takes the lines above the one it lands in front of",
            note.message,
        );
    }

    // The comment stayed where it was in the text — and now introduces `c`.
    var settled = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = asks[1] });
    defer settled.deinit();
    var re = try test_support.Reloaded.init(gpa, fx.source, &settled);
    defer re.deinit();
    const under = "; where it opens\n(section :name c";
    try testing.expect(std.mem.indexOf(u8, re.text(), under) != null);

    // The root that LED with the comment moves last: its own comment is the
    // one lost (`losesTrivia`), and nothing stands under one — one note.
    var last = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = .{
        .what = .section,
        .name = "b",
        .after = "c",
    } });
    defer last.deinit();
    try testing.expectEqual(@as(usize, 1), last.diags.items().len);
    try testing.expect(std.mem.indexOf(u8, last.diags.items()[0].message, "is lost") != null);

    // A bare root moved last says nothing at all.
    var plain = try plan(gpa, fx.doc_(), &fx.tree, .{ .reorder = .{
        .what = .section,
        .name = "a",
        .after = "c",
    } });
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 0), plain.diags.items().len);
}

test "ops: the Tide headline — Close renamed to Intake with every reference, reordered, every value kept" {
    // The plan's own sentence: "Rename Close to Intake, retarget
    // references, reorder its declaration and preserve values." The rename
    // IS the retargeting — every reference follows the name — and the two
    // operations are planned one over the document the other left, as a
    // host does between them.
    const gpa = testing.allocator;
    const source = try tide(gpa);
    defer gpa.free(source);
    var fx = try test_support.Fixture.init(gpa, source);
    defer fx.deinit();

    var renamed = try plan(gpa, fx.doc_(), &fx.tree, .{
        .rename = .{ .what = .section, .from = "close", .to = "intake" },
    });
    defer renamed.deinit();
    var first = try test_support.Reloaded.init(gpa, fx.source, &renamed);
    defer first.deinit();
    // …and the renamed document is, byte for byte, the fixture the CLI
    // golden `edit-tide-reorder` reads (`tools/cli_golden.sh`).
    const fixture = try readRepo(gpa, "src/cli/testdata/tide-renamed.sjon");
    defer gpa.free(fixture);
    try testing.expectEqualStrings(fixture, first.text());

    var moved = try plan(gpa, first.doc_(), &first.fixture.tree, .{
        .reorder = .{ .what = .section, .name = "intake", .after = "chorus" },
    });
    defer moved.deinit();
    try testing.expect(!moved.summary.refused);
    try testing.expectEqual(@as(usize, 2), moved.actions.len);
    try testing.expectEqual(@as(usize, 0), moved.diags.items().len);
    var final = try test_support.Reloaded.init(gpa, first.applied.text, &moved);
    defer final.deinit();

    // Every resolved position is what it was: the sections by name, since
    // their declaration order is the one thing that changed, and
    // everything else in place.
    const was: *const doc.Doc = fx.doc_();
    const now: *const doc.Doc = final.doc_();
    try testing.expectEqual(was.sections.len, now.sections.len);
    for (was.sections) |a| {
        const name = if (std.mem.eql(u8, a.name, "close")) "intake" else a.name;
        var found = false;
        for (now.sections) |b| {
            if (!std.mem.eql(u8, b.name, name)) continue;
            found = true;
            try testing.expectEqual(a.at, b.at);
            try testing.expectEqual(a.dur, b.dur);
        }
        try testing.expect(found);
    }
    try testing.expectEqualStrings("intake", now.sections[2].name);
    try expectSameTicks(was, now);

    // …and it exports the absolute twin's score, from the transport on:
    // the scenes in the new declaration order, and nothing else different.
    var ex = try export_support.fromText(gpa, final.applied.text);
    defer ex.deinit();
    var score = try exporter.exportScore(gpa, &ex.doc, &ex.derived, &.{}, .{});
    defer score.deinit();
    const twin_text = try readRepo(gpa, "docs/plans/tide/expected/rename-close.score.sjon");
    defer gpa.free(twin_text);
    const got = try fromTransport(gpa, score.text);
    defer gpa.free(got);
    const twin = try fromTransport(gpa, twin_text);
    defer gpa.free(twin);
    try testing.expectEqualStrings(twin, got);
}
