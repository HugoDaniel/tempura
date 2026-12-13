//! Applying a plan: the actions, in an order that makes every address
//! valid when it is reached, spliced into the document's own bytes.

const std = @import("std");
const sjon = @import("sjon");

const Diag = @import("../Diag.zig");
const Plan = @import("Plan.zig");
const locate = @import("locate.zig");
const revision_file = @import("revision.zig");

const testing = std.testing;

pub const Error = error{OutOfMemory};

/// What `apply` returns: the document the plan produced, and the report.
///
/// `text` is sentinel-terminated because the next question asked of it is
/// always "parse this again" — a host re-plans against the document it
/// just got back, and SJON's parser takes a `[:0]const u8`.
pub const Applied = struct {
    text: [:0]u8,
    diags: Diag.List,
    arena: std.heap.ArenaAllocator,

    /// Frees the text and the report; a host that re-parses the text
    /// does so before this.
    pub fn deinit(self: *Applied) void {
        self.arena.deinit();
        self.diags.deinit();
        self.* = undefined;
    }
};

/// Apply `p` to `text` and return the edited document.
///
/// The actions are SEQUENCED first, so that each address is valid when it
/// is reached (plan 07, "The contract"):
///
///   1. the four that change a node in place (`set_keyword`,
///      `remove_keyword`, `replace`, `wrap`), in the plan's own order —
///      they move bytes and never structure, so no address depends on
///      them;
///   2. `remove_positional`, right to left: within one container the
///      higher slot first, and a container inside another before the
///      container itself;
///   3. `insert_positional`, left to right within a container (an index
///      is the slot the child occupies in the document the plan
///      produces, so the lower one goes in first) and again innermost
///      container first;
///   4. `remove_root`, right to left;
///   5. `insert_root`, left to right, the append last.
///
/// Roots go last for the reason §11.3 gives them their own container:
/// a root inserted or removed renumbers every root after it, and every
/// other action names its root by that number.
///
/// Between actions the document is re-parsed, because a spliced span
/// moves every byte coordinate after it — so a plan never relies on an
/// address surviving a prior action. Each action goes through SJON's own
/// single-edit entry (`sjon.applyEdit`) with the `.preserve` layout,
/// threaded here rather than folded inside SJON's batch (`applyEdits`),
/// whose preserve fold is documented as observably identical to exactly
/// this: threading single edits. Layout is `.preserve`: every byte
/// outside a touched span is the author's, comments included (§11.5,
/// §11.6).
///
/// It is threaded HERE so the text's length can be read between splices.
/// SJON holds every source it parses to its file ceiling (`ceiling`) as a
/// PRECONDITION — an assertion, undefined behaviour in `ReleaseSmall` —
/// and a plan can GROW a text (an insert, a duplicate), so a document
/// inside the ceiling can be past it one splice later. No text past it is
/// ever handed to SJON, and none is ever returned: `Applied.text` is
/// within the ceiling whenever `text` was, so the host's next parse of it
/// (`tpr_apply`'s reload) holds SJON's precondition too.
///
/// A batch is all-or-nothing. An action SJON refuses aborts the whole
/// apply, the document comes back untouched, and the refusal rides out
/// as a `sjon_diagnostic` — SJON's complaint in SJON's words, which is
/// how every other part of this repo carries one. An action that is not
/// JSON at all is refused the same way (see `Actions.read`), and so is a
/// splice that would take the text past the ceiling, or a `text` already
/// past it: the ceiling is SJON's, so its refusal is too.
///
/// ## A plan is committed against the text it was made against
///
/// A plan's addresses are places in the text its planner read
/// (`Plan.revision`). Applied to another text they still splice — onto
/// whatever now stands at those places — so that is refused before the
/// first splice: `plan_stale`, naming the revision the plan was made
/// against and the one `text` has, and the document comes back untouched.
/// One question, asked here for every host: a plan a planner made carries
/// its revision; a list a host handed back carries one when the host
/// stated it (`Plan.fromHandedJson`'s object) and commits unchecked when
/// it did not, as a bare list always has.
pub fn apply(gpa: std.mem.Allocator, text: [:0]const u8, p: *const Plan.Plan) Error!Applied {
    return applyWithin(gpa, text, p, ceiling);
}

/// SJON's file ceiling, `Binary.MAX_FILE_SIZE` (256 MiB): the longest
/// source `sjon.parse`, `sjon.validateDocument` and `sjon.applyEdit`
/// accept — each asserts it — and so the longest text `apply` splices
/// into or hands back.
pub const ceiling: usize = sjon.Binary.MAX_FILE_SIZE;

/// `apply` under a ceiling of `limit` bytes. The public entry passes
/// SJON's own; the tests pass a small one, because a plan that grows a
/// document past 256 MiB is not something a unit test should allocate.
fn applyWithin(
    gpa: std.mem.Allocator,
    text: [:0]const u8,
    p: *const Plan.Plan,
    limit: usize,
) Error!Applied {
    std.debug.assert(limit <= ceiling);
    p.invariants();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    const whole = wholeOf(text);

    // Before anything is spliced: a plan that states its revision is
    // committed against that text and no other.
    if (try staleReport(text, p, &diags)) return untouched(text, diags, &arena);
    if (text.len > limit) {
        try stands(
            &diags,
            whole,
            "the document is {d} bytes, past SJON's file ceiling of {d}, so no edit can be " ++
                "spliced into it",
            .{ text.len, limit },
        );
        return untouched(text, diags, &arena);
    }
    if (p.actions.len == 0) return untouched(text, diags, &arena);

    const ordered = try gpa.dupe(Plan.Action, p.actions);
    defer gpa.free(ordered);
    // Insertion sort: stable, which is what keeps two actions the
    // sequencing does not separate in the order the plan put them.
    std.sort.insertion(Plan.Action, ordered, {}, before);

    var actions: Actions = .{};
    defer actions.deinit(gpa);
    if (try actions.read(gpa, ordered)) |bad| {
        try stands(
            &diags,
            whole,
            "action {d} of the plan is not JSON ({s})",
            .{ bad.index, bad.why },
        );
        return untouched(text, diags, &arena);
    }

    switch (try fold(gpa, arena.allocator(), text, actions.values.items, limit)) {
        .text => |edited| {
            // The postcondition the header promises: never a text past
            // the ceiling that the caller did not hand in.
            std.debug.assert(edited.len <= limit);
            return .{ .text = edited, .diags = diags, .arena = arena };
        },
        .refused => |why| {
            try stands(&diags, whole, "SJON refused the edit: {s}", .{why});
            return untouched(text, diags, &arena);
        },
        .too_large => |over| {
            try stands(
                &diags,
                whole,
                "action {d} of the plan would make the document {d} bytes, past SJON's file " ++
                    "ceiling of {d}",
                .{ over.index, over.len, limit },
            );
            return untouched(text, diags, &arena);
        },
    }
}

/// Every refusal here ends the same way — the document is exactly what
/// the caller handed in — so that half of its sentence is spelled once.
/// `what` says what SJON, or the plan's own text, did.
fn stands(diags: *Diag.List, span: Diag.Span, comptime what: []const u8, args: anytype) Error!void {
    return diags.add(
        .sjon_diagnostic,
        .err,
        span,
        what ++ "; the document is left as it was",
        args,
    );
}

/// `Plan.revision` against `text`: a plan that states its revision is
/// committed against that text and no other. Adds the `plan_stale` report
/// to `diags` and answers true when it did.
fn staleReport(text: []const u8, p: *const Plan.Plan, diags: *Diag.List) Error!bool {
    if (std.mem.eql(u8, &p.revision, &revision_file.unstated)) return false;
    const found = revision_file.revision(text);
    if (std.mem.eql(u8, &p.revision, &found)) return false;
    try revision_file.sayStale(diags, "this plan", p.revision, found);
    return true;
}

/// The span every refusal of the whole document carries: all of it, as
/// far as a `Diag.Span` can say — a text past `u32` is past the ceiling
/// and refused before any other span is asked of it.
fn wholeOf(text: []const u8) Diag.Span {
    return .{ .start = 0, .end = @intCast(@min(text.len, std.math.maxInt(u32))) };
}

/// The answer that leaves the document as it was: `text` copied into
/// `arena`, which the returned value then owns with `diags`. On an
/// allocation failure both are still `apply`'s, freed by its `errdefer`s.
fn untouched(text: [:0]const u8, diags: Diag.List, arena: *std.heap.ArenaAllocator) Error!Applied {
    const copy = try arena.allocator().dupeZ(u8, text);
    return .{ .text = copy, .diags = diags, .arena = arena.* };
}

/// What threading a plan's actions through `text` came to.
const Folded = union(enum) {
    /// The edited document, in the result's arena, within the ceiling.
    text: [:0]u8,
    /// SJON refused an action; the name of its error, static.
    refused: []const u8,
    /// The action at `index` of the sequenced order would have made the
    /// text `len` bytes, past the ceiling.
    too_large: struct { index: usize, len: usize },
};

/// `values` spliced into `text` one at a time, each through
/// `sjon.applyEdit` under `.preserve`, with the length read after every
/// splice and before the next parse: every text SJON is handed is within
/// `limit`, and so is the answer. The intermediates are `gpa`'s and freed
/// as the fold moves on; only the last lands in `arena`.
///
/// Bounded by `values`, one splice each.
fn fold(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    text: [:0]const u8,
    values: []const std.json.Value,
    limit: usize,
) Error!Folded {
    var owned: ?[:0]u8 = null;
    defer if (owned) |o| gpa.free(o);
    var cur: [:0]const u8 = text;
    for (values, 0..) |value, i| {
        std.debug.assert(cur.len <= limit);
        const next = sjon.applyEdit(gpa, cur, value, .{ .layout = .preserve }) catch |e|
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .refused = @errorName(e) },
            };
        defer next.deinit();
        if (next.data.len > limit) return .{ .too_large = .{ .index = i, .len = next.data.len } };

        const last = i + 1 == values.len;
        const into = if (last) arena else gpa;
        const spliced = try into.dupeZ(u8, next.data);
        if (last) return .{ .text = spliced };
        if (owned) |o| gpa.free(o);
        owned = spliced;
        cur = spliced;
    }
    // An empty batch: `apply` answers that one before it folds, and the
    // answer would be the text as it came.
    return .{ .text = try arena.dupeZ(u8, cur) };
}

/// The plan's actions, parsed back into the values SJON's editor takes.
/// Each `Parsed` owns its value's memory; `deinit` frees them all.
const Actions = struct {
    parsed: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty,
    values: std.ArrayList(std.json.Value) = .empty,

    /// The first action that did not parse: its place in the sequenced
    /// order, and the name of what std.json said.
    const Bad = struct { index: usize, why: []const u8 };

    fn deinit(self: *Actions, gpa: std.mem.Allocator) void {
        for (self.parsed.items) |*one| one.deinit();
        self.parsed.deinit(gpa);
        self.values.deinit(gpa);
    }

    /// Parse every action of `ordered`, or answer the first that is not
    /// JSON.
    ///
    /// None should be: the builder writes each action, `value`'s writers
    /// refuse a number JSON cannot spell rather than print `inf`, and
    /// `fromActionsJson` keeps only text this same parse took. But a
    /// `Plan` is a host's value too, and this used to be `unreachable` —
    /// a `revalue` of `1e39` reached it through an f32 infinity — so a
    /// text that does not parse gets the refusal every other defect gets.
    fn read(self: *Actions, gpa: std.mem.Allocator, ordered: []const Plan.Action) Error!?Bad {
        // Both lists are sized before the first parse, so a parsed action
        // is on `parsed` — and freed by `deinit` — the moment it exists:
        // an append that ran out of memory after a parse used to drop one.
        try self.parsed.ensureTotalCapacity(gpa, ordered.len);
        try self.values.ensureTotalCapacity(gpa, ordered.len);
        for (ordered, 0..) |action, i| {
            const one = std.json.parseFromSlice(std.json.Value, gpa, action.json, .{}) catch |e|
                switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .index = i, .why = @errorName(e) },
                };
            self.parsed.appendAssumeCapacity(one);
            self.values.appendAssumeCapacity(one.value);
        }
        return null;
    }
};

/// Which pass an action belongs to. The order is the contract above.
fn pass(kind: Plan.Kind) u8 {
    return switch (kind) {
        .set_keyword, .remove_keyword, .replace, .wrap => 0,
        .remove_positional => 1,
        .insert_positional => 2,
        .remove_root => 3,
        .insert_root => 4,
    };
}

fn before(_: void, x: Plan.Action, y: Plan.Action) bool {
    const px = pass(x.kind);
    const py = pass(y.kind);
    if (px != py) return px < py;
    return switch (px) {
        // In place: nothing to order, and the sort is stable.
        0 => false,
        1, 2 => blk: {
            // A container nested inside another is edited first, so the
            // outer edit cannot move it; `Site.order` puts a prefix
            // before what extends it, so "innermost first" is `.gt`.
            switch (locate.Site.order(x.site, y.site)) {
                .lt => break :blk false,
                .gt => break :blk true,
                .eq => {},
            }
            const sx = x.slot.?;
            const sy = y.slot.?;
            break :blk if (px == 1) sx > sy else sx < sy;
        },
        3 => x.slot.? > y.slot.?,
        // An omitted index is the append spelling (§11.3) and so names
        // the far end of the root list.
        4 => (x.slot orelse std.math.maxInt(u32)) < (y.slot orelse std.math.maxInt(u32)),
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------

const fixture: [:0]const u8 =
    \\(timeline :title "impulsos" :length 8bar)
    \\
    \\; the lane the editor is pointed at
    \\(lane :name flash :target flash
    \\  ; the downbeat
    \\  (note :at 0q :dur 0.5q :key 36 :vel 110)
    \\  (note :at 1q :dur 0.5q :key 60 :vel 90)
    \\  (note :at 2q :dur 0.5q :key 62 :vel 90))
    \\(cue :name "bar 41" :at 40bar)
    \\
;

test "apply: a hand-written plan reaches the document byte for byte, comments intact" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();

    const lane: locate.Site = .{ .root = 1, .path = &.{} };
    const first: locate.Site = .{ .root = 1, .path = &.{.{ .index = 0 }} };
    const cue: locate.Site = .{ .root = 2, .path = &.{} };

    try b.setKeyword(first, "vel", "120");
    try b.setKeyword(cue, "at", "{\"$num\":[41,\"bar\"]}");
    try b.setKeyword(lane, "target", "{\"$sym\":\"strobe\"}");

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(
        \\(timeline :title "impulsos" :length 8bar)
        \\
        \\; the lane the editor is pointed at
        \\(lane :name flash :target strobe
        \\  ; the downbeat
        \\  (note :at 0q :dur 0.5q :key 36 :vel 120)
        \\  (note :at 1q :dur 0.5q :key 60 :vel 90)
        \\  (note :at 2q :dur 0.5q :key 62 :vel 90))
        \\(cue :name "bar 41" :at 41bar)
        \\
    , applied.text);
}

test "apply: removals run right to left and inserts land after them" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();

    const lane: locate.Site = .{ .root = 1, .path = &.{} };

    // Planned in document order, applied in the order that keeps each
    // address valid: the insert first in the list, the two removals
    // right to left before it.
    try b.insertPositional(
        lane,
        1,
        "{\"$form\":\"note\",\"at\":{\"$num\":[4,\"q\"]}," ++
            "\"dur\":{\"$num\":[0.5,\"q\"]},\"key\":64}",
    );
    try b.removePositional(lane, 0);
    try b.removePositional(lane, 1);

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(
        \\(timeline :title "impulsos" :length 8bar)
        \\
        \\; the lane the editor is pointed at
        \\(lane :name flash :target flash
        \\  (note :at 2q :dur 0.5q :key 62 :vel 90)
        \\  (note :at 4q :dur 0.5q :key 64))
        \\(cue :name "bar 41" :at 40bar)
        \\
    , applied.text);
}

test "apply: roots go last, so a root insert never renumbers a pending path" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();

    // The root insert is planned FIRST and must still run last: it
    // renumbers every root after it, and the `set_keyword` below names
    // root 2 as the document stands now.
    //
    // It lands AFTER the comment that leads root 1, because a root's own
    // span starts past its leading comments and that is where §11.6
    // splices "before the index-th root" — the comment is about the lane,
    // and an insert never copies a comment. Planning a root insert as an
    // APPEND after the last root of the same head (plan 07's rule) is
    // what keeps that out of the way in practice.
    try b.insertRoot(1, "{\"$form\":\"meter-point\",\"at\":{\"$num\":[0,\"bar\"]},\"sig\":[3,4]}");
    try b.setKeyword(.{ .root = 2, .path = &.{} }, "at", "{\"$num\":[41,\"bar\"]}");

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(
        \\(timeline :title "impulsos" :length 8bar)
        \\
        \\; the lane the editor is pointed at
        \\(meter-point :at 0bar :sig [3 4])
        \\(lane :name flash :target flash
        \\  ; the downbeat
        \\  (note :at 0q :dur 0.5q :key 36 :vel 110)
        \\  (note :at 1q :dur 0.5q :key 60 :vel 90)
        \\  (note :at 2q :dur 0.5q :key 62 :vel 90))
        \\(cue :name "bar 41" :at 41bar)
        \\
    , applied.text);
}

test "apply: an empty plan returns the document unchanged" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();
    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(fixture, applied.text);
}

test "apply: a replace under a keyword lands on the token and keeps every other byte" {
    // `["expr",1,0,0]` is a formula lane's landmark token. A `replace` is
    // lowered to ONE text edit over the target's own span (§11.6), so the
    // compound expression around the token — and the comment inside it —
    // are the author's bytes, untouched. The smallest edit a `retarget`
    // makes.
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\(lane :name sea-time :kind formula :target seaBeat
        \\  ; the pullback
        \\  :expr (+ 17 (since (start close) ; the close
        \\          )))
        \\
    ;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();
    try b.replace(
        .{ .root = 0, .path = &.{
            .{ .key = "expr" }, .{ .index = 1 }, .{ .index = 0 }, .{ .index = 0 },
        } },
        "{\"$sym\":\"chorus\"}",
    );

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, source, &p);
    defer applied.deinit();

    try testing.expect(!applied.diags.hasErrors());
    try testing.expectEqualStrings(
        \\(lane :name sea-time :kind formula :target seaBeat
        \\  ; the pullback
        \\  :expr (+ 17 (since (start chorus) ; the close
        \\          )))
        \\
    , applied.text);
}

test "apply: an action SJON refuses leaves the document alone and says so" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();

    // Root 9 does not exist. Nothing in this repo plans one; a host that
    // hands `apply` a stale plan gets its document back untouched.
    try b.setKeyword(.{ .root = 9, .path = &.{} }, "at", "0");

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(applied.diags.hasErrors());
    try testing.expectEqual(Diag.Code.sjon_diagnostic, applied.diags.items()[0].code);
    try testing.expectEqualStrings(fixture, applied.text);
}

test "apply: an action that is not JSON leaves the document alone and says so" {
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();

    // `inf` is what `{d}` used to print for an f32 infinity; the builder
    // checks only that an action is one object, and this parse was
    // `unreachable`. A later action that is fine does not rescue it.
    try b.setKeyword(.{ .root = 1, .path = &.{.{ .index = 0 }} }, "vel", "120");
    try b.setKeyword(.{ .root = 1, .path = &.{.{ .index = 1 }} }, "value", "inf");

    var p = try b.finish();
    defer p.deinit();

    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();

    try testing.expect(applied.diags.hasErrors());
    try testing.expectEqual(Diag.Code.sjon_diagnostic, applied.diags.items()[0].code);
    try testing.expectEqualStrings(fixture, applied.text);
}

/// One note inserted at slot `slot` of the fixture's lane: a splice that
/// GROWS the text, which is what the ceiling tests need.
fn growBy(b: *Plan.Builder, slot: u32) !void {
    try b.insertPositional(
        .{ .root = 1, .path = &.{} },
        slot,
        "{\"$form\":\"note\",\"at\":{\"$num\":[4,\"q\"]}," ++
            "\"dur\":{\"$num\":[0.5,\"q\"]},\"key\":64}",
    );
}

/// The length `apply` gives the fixture under `p` with SJON's own ceiling.
fn appliedLen(p: *const Plan.Plan) !usize {
    var applied = try apply(testing.allocator, fixture, p);
    defer applied.deinit();
    try testing.expect(!applied.diags.hasErrors());
    return applied.text.len;
}

/// `applyWithin` under `limit` refuses `p`: one `sjon_diagnostic`, and
/// the fixture back byte for byte.
fn expectRefusedWithin(p: *const Plan.Plan, limit: usize) !void {
    var applied = try applyWithin(testing.allocator, fixture, p, limit);
    defer applied.deinit();
    try testing.expectEqual(@as(usize, 1), applied.diags.items().len);
    try testing.expectEqual(Diag.Code.sjon_diagnostic, applied.diags.items()[0].code);
    try testing.expect(std.mem.indexOf(u8, applied.diags.items()[0].message, "ceiling") != null);
    try testing.expectEqualStrings(fixture, applied.text);
}

test "apply: a splice that would grow the document past SJON's ceiling is refused, untouched" {
    // SJON asserts every source it parses is within `Binary.MAX_FILE_SIZE`
    // — undefined behaviour in ReleaseSmall — and an insert GROWS the
    // text, so a document inside the ceiling was one splice from a parse
    // past it, and `tpr_apply` re-parses what `apply` hands back. The
    // real ceiling is 256 MiB, so the test drives `applyWithin`, the
    // entry `apply` calls with it, under a ceiling the fixture sits just
    // below.
    const gpa = testing.allocator;
    try testing.expectEqual(@as(usize, sjon.Binary.MAX_FILE_SIZE), ceiling);

    var one: Plan.Builder = .init(gpa);
    errdefer one.deinit();
    try growBy(&one, 0);
    var first = try one.finish();
    defer first.deinit();
    const after_first = try appliedLen(&first);
    try testing.expect(after_first > fixture.len);

    // At the ceiling exactly the edit lands; a byte under it, refused.
    {
        var applied = try applyWithin(gpa, fixture, &first, after_first);
        defer applied.deinit();
        try testing.expect(!applied.diags.hasErrors());
        try testing.expectEqual(after_first, applied.text.len);
    }
    try expectRefusedWithin(&first, after_first - 1);

    // Two inserts, the first inside the ceiling and the second past it:
    // all-or-nothing, so the answer is the document as it CAME, not the
    // text after the first splice.
    var two: Plan.Builder = .init(gpa);
    errdefer two.deinit();
    try growBy(&two, 0);
    try growBy(&two, 1);
    var both = try two.finish();
    defer both.deinit();
    try testing.expect(try appliedLen(&both) > after_first);
    try expectRefusedWithin(&both, after_first);

    // …and a document already past the ceiling is never parsed at all.
    try expectRefusedWithin(&first, fixture.len - 1);
}

test "apply: a plan that states another revision is plan_stale, and the document stands" {
    // The hazard (SJON §11.2): an address is where a node is. This plan
    // was made against the fixture; committed against a text whose first
    // bytes were padded away, its `root 1` would be another lane's
    // neighbour — so it is refused before the first splice, naming both
    // revisions, and the document comes back as it went in.
    const gpa = testing.allocator;
    const stale = revision_file.revision(fixture);
    try testing.expect(!std.mem.eql(u8, &stale, &revision_file.unstated));

    const moved = "; the fixture, one comment longer\n" ++ fixture;
    try testing.expect(!std.mem.eql(u8, &stale, &revision_file.revision(moved)));

    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();
    const lane: locate.Site = .{ .root = 1, .path = &.{} };
    try b.setKeyword(.{ .root = 1, .path = &.{.{ .index = 0 }} }, "vel", "120");
    try b.removePositional(lane, 2);
    b.revision = stale;
    var p = try b.finish();
    defer p.deinit();
    try testing.expectEqual(stale, p.revision);

    var refused = try apply(gpa, moved, &p);
    defer refused.deinit();
    try testing.expectEqual(@as(usize, 1), refused.diags.count(.plan_stale));
    try testing.expectEqual(@as(usize, 0), refused.diags.count(.sjon_diagnostic));
    const said = refused.diags.items()[0];
    try testing.expectEqual(Diag.Severity.err, said.severity);
    try testing.expectEqual(Diag.Span{ .start = 0, .end = 0 }, said.span);
    try testing.expect(std.mem.indexOf(u8, said.message, &stale) != null);
    try testing.expect(std.mem.indexOf(u8, said.message, &revision_file.revision(moved)) != null);
    try testing.expectEqualStrings(moved, refused.text);

    // …against the text it WAS made against it commits, and the
    // transaction's own document is what it always was.
    var applied = try apply(gpa, fixture, &p);
    defer applied.deinit();
    try testing.expect(!applied.diags.hasErrors());
    try testing.expect(!std.mem.eql(u8, applied.text, fixture));
}

test "apply: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails with
    // error.OutOfMemory and testing.allocator sees no leak; past the last
    // index it succeeds. Bounded by the number of allocations the call
    // makes, which the loop discovers. The plan is built once, with the
    // testing allocator, and holds one action of each pass so every
    // stage of the sequencing and every splice is reached.
    const gpa = testing.allocator;
    var b: Plan.Builder = .init(gpa);
    errdefer b.deinit();
    const lane: locate.Site = .{ .root = 1, .path = &.{} };
    try b.setKeyword(.{ .root = 1, .path = &.{.{ .index = 0 }} }, "vel", "120");
    try b.removePositional(lane, 2);
    try b.insertPositional(lane, 0, "{\"$form\":\"note\",\"at\":{\"$num\":[4,\"q\"]},\"key\":64}");
    try b.insertRoot(null, "{\"$form\":\"cue\",\"name\":\"end\",\"at\":{\"$num\":[1,\"bar\"]}}");
    var p = try b.finish();
    defer p.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = apply(failing.allocator(), fixture, &p);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            var value = try result;
            defer value.deinit();
            try testing.expect(!value.diags.hasErrors());
            break;
        }
    }
}
