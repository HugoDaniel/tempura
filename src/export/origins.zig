//! Origins lowered: a formula lane's `(since …)` and `(progress …)` forms
//! become pacer expressions, byte for byte, at export.
//!
//! The document keeps an origin as a RELATION landed at load
//! (`Doc.Origin`), with the span of its form in the document text, and
//! `Lane.expr_src` keeps the expression verbatim beside `Lane.expr_span`,
//! where that text sits in the document. So an origin's span less the
//! expression's start is where its form sits inside the expression: this
//! file replaces exactly those bytes and reads nothing else — the loader
//! walked the expression once, and a second reader here could only
//! disagree with it.
//!
//! ## The lowering is exact, or the lane is not emitted
//!
//! pacer binds `beat = tick / ticks_per_beat` as one f64 division
//! (`pacer/src/ExprTrack.zig` `bindTime`), so `q(P) = f64(P) / f64(tpb)`
//! is the value pacer computes at the origin's tick. The replacement
//! spells `q(P)` as the shortest FIXED decimal that reads back as exactly
//! that f64 (`pos.shortestExact`); `(- beat N)` is then exactly 0 there,
//! and a `progress` is exactly 0 at its first end and exactly 1 at its
//! second (`(q2 − q1) / (q2 − q1)`, both computed in f64).
//!
//! That is exact only when pacer's `beat` IS the musical beat wherever the
//! expression is evaluated: beats mode, and one beat length throughout
//! (`score.zig` decides both once per export and raises
//! `origin_unsupported` per origin when either fails, before this file is
//! reached). An origin the loader dropped is not lowered either — the
//! expression still carries its form, so the lane is skipped rather than
//! emitted with a form pacer would refuse.
//!
//! `lower` allocates the replacement text in the caller's arena; the
//! caller frees it with the rest of the score.

const std = @import("std");
const testing = std.testing;

const Diag = @import("../Diag.zig");
const doc = @import("../doc/doc.zig");
const pos = @import("pos.zig");

const Allocator = std.mem.Allocator;

/// Lowering can only fail the way any allocation does. Every defect of a
/// document is a diagnostic on the list the caller hands over.
pub const Error = error{OutOfMemory};

/// The lane's expression with every origin's bytes replaced, or null when
/// it must not be emitted: the load dropped an origin of this lane (its
/// diagnostic already said why), a `progress` whose two ends landed on one
/// pacer tick (`origin_span`, said here), or a value built by hand whose
/// spans the expression does not hold. A lane that never named an origin
/// is the caller's old path and answers null too.
///
/// `mapper` must be in beats mode; both quantizations are counted by it
/// like any other position. The text is the caller arena's.
pub fn lower(
    arena: Allocator,
    lane: *const doc.Lane,
    mapper: *pos.Mapper,
    diags: *Diag.List,
) Error!?[]const u8 {
    const src = lane.expr_src orelse return null;
    if (lane.origins.len == 0 and !lane.origins_dropped) return null;
    // The load dropped an origin and left its form in the text: pacer
    // would refuse the score this came from.
    if (lane.origins_dropped) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    var at: usize = 0;
    for (lane.origins) |origin| {
        const form = inExpression(lane, origin) orelse return null;
        // The loader collects in reading order; anything else is a value
        // built by hand, and replacing by it would tear the expression.
        if (form.start < at) return null;
        try out.appendSlice(arena, src[at..form.start]);
        const replacement = (try lowerOne(arena, origin, mapper, diags)) orelse return null;
        try out.appendSlice(arena, replacement);
        at = form.end;
    }
    try out.appendSlice(arena, src[at..]);
    return try out.toOwnedSlice(arena);
}

/// Where `origin`'s form sits inside the lane's expression: its document
/// span less the expression's start. Null for a span the expression does
/// not hold — a `Doc` built without source text, which is never lowered
/// from a guess.
fn inExpression(lane: *const doc.Lane, origin: doc.Origin) ?Diag.Span {
    const src = lane.expr_src.?;
    const base = lane.expr_span.start;
    if (origin.span.start < base or origin.span.end < origin.span.start) return null;
    const start = origin.span.start - base;
    const end = origin.span.end - base;
    if (end > src.len) return null;
    return .{ .start = start, .end = end };
}

/// One origin's pacer expression: `(- beat N)` for a `since`, and the
/// normalized window for a `progress`. Null, the diagnostic said, when a
/// progress window quantized shut.
fn lowerOne(
    arena: Allocator,
    origin: doc.Origin,
    mapper: *pos.Mapper,
    diags: *Diag.List,
) Error!?[]const u8 {
    const tpb: f64 = @floatFromInt(pos.ticksPerBeat(mapper.beatsPerBar()));
    const first = mapper.position(origin.from_tick);
    var n_buf: [pos.exact_buf_len]u8 = undefined;
    const a = pos.shortestExact(&n_buf, quotient(first, tpb)) orelse return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    switch (origin.kind) {
        .since => try out.print(arena, "(- beat {s})", .{a}),
        .progress => {
            const last = mapper.position(origin.until_tick);
            const q1 = quotient(first, tpb);
            const q2 = quotient(last, tpb);
            const span = q2 - q1;
            if (last <= first or !(span > 0)) {
                try diags.add(
                    .origin_span,
                    .err,
                    origin.span,
                    "progress needs a window that opens before it closes",
                    .{},
                );
                return null;
            }
            var s_buf: [pos.exact_buf_len]u8 = undefined;
            const s = pos.shortestExact(&s_buf, span) orelse return null;
            switch (origin.outside) {
                .clamp => try out.print(arena, "(clamp (/ (- beat {s}) {s}) 0 1)", .{ a, s }),
                .extend => try out.print(arena, "(/ (- beat {s}) {s})", .{ a, s }),
            }
        },
    }
    return try out.toOwnedSlice(arena);
}

/// pacer's own division: `beat = tick / ticks_per_beat`.
fn quotient(tick: i64, tpb: f64) f64 {
    return @as(f64, @floatFromInt(tick)) / tpb;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const q = @import("../time/Grid.zig").TPQ;

/// A relation for the fixtures: only its edge and target ever matter to a
/// lowering, which works from the landed ticks.
fn relation(edge: doc.Edge, target: []const u8) doc.Relation {
    return .{
        .edge = edge,
        .target = target,
        .offset = null,
        .span = .{ .start = 0, .end = 0 },
        .target_span = .{ .start = 0, .end = 0 },
        .offset_span = .{ .start = 0, .end = 0 },
    };
}

fn since(edge: doc.Edge, target: []const u8, tick: i64) doc.Origin {
    return .{ .kind = .since, .span = .{ .start = 0, .end = 0 }, .from = relation(
        edge,
        target,
    ), .from_tick = tick };
}

fn progress(
    from_tick: i64,
    until_tick: i64,
    outside: doc.Origin.Outside,
) doc.Origin {
    return .{
        .kind = .progress,
        .span = .{ .start = 0, .end = 0 },
        .from = relation(.start, "close"),
        .until = relation(.end, "close"),
        .outside = outside,
        .from_tick = from_tick,
        .until_tick = until_tick,
    };
}

/// The first bytes of an origin's form, by kind.
fn needle(kind: doc.Origin.Kind) []const u8 {
    return switch (kind) {
        .since => "(since",
        .progress => "(progress",
    };
}

/// `origin` as the loader keeps it for a form of its kind inside `expr`,
/// searching from `from`: its span becomes the whole form, in the
/// coordinates a document gives when the expression starts it. `from`
/// picks the occurrence — a string or a comment may spell the form first.
fn inExpr(expr: []const u8, from: usize, origin: doc.Origin) doc.Origin {
    var o = origin;
    const start = std.mem.indexOfPos(u8, expr, from, needle(o.kind)).?;
    o.span = .{ .start = @intCast(start), .end = @intCast(formEnd(expr, start)) };
    return o;
}

/// The byte past the `)` that closes the form opening at `start`. An
/// origin's form holds symbols, numbers and keywords — no string and no
/// comment — so a paren count is its whole grammar.
fn formEnd(expr: []const u8, start: usize) usize {
    var depth: usize = 0;
    var i = start;
    while (i < expr.len) : (i += 1) {
        if (expr[i] == '(') depth += 1;
        if (expr[i] == ')') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return expr.len;
}

/// One lane with one expression and the origins a load would have kept:
/// the expression is the whole of a document's text, as the tests number
/// their spans.
fn testLane(expr: []const u8, origins: []doc.Origin) doc.Lane {
    return .{
        .name = "f",
        .kind = .formula,
        .target = "f",
        .range = null,
        .binding = null,
        .notes = &.{},
        .keyframes = &.{},
        .clips = &.{},
        .query_src = null,
        .expr_src = expr,
        .expr_span = .{ .start = 0, .end = @intCast(expr.len) },
        .origins = origins,
        .span = .{ .start = 0, .end = 0 },
    };
}

/// `lower` in beats mode under `[n d]`, into a test arena.
fn lowered(
    arena: Allocator,
    expr: []const u8,
    origins: []doc.Origin,
    n: u8,
    d: u8,
    diags: *Diag.List,
) !?[]const u8 {
    var mapper: pos.Mapper = .{ .mode = .{ .beats = .{ .n = n, .d = d } } };
    const l = testLane(expr, origins);
    return lower(arena, &l, &mapper, diags);
}

test "origins.lower: since and progress become pacer expressions, bytes elsewhere verbatim" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // The brief's own examples, under Tide's [4 4] and its quarter beat.
    const cases = [_]struct { expr: []const u8, origin: doc.Origin, want: []const u8 }{
        .{ .expr = "(since (at-cue accent))", .origin = since(
            .at_cue,
            "accent",
            24 * q,
        ), .want = "(- beat 24)" },
        .{ .expr = "(+ 17 (since (start close)))", .origin = since(
            .start,
            "close",
            16 * q,
        ), .want = "(+ 17 (- beat 16))" },
        .{ .expr = "(since (start chorus -1b))", .origin = since(
            .start,
            "chorus",
            23 * q,
        ), .want = "(- beat 23)" },
        .{ .expr = "(since (at-cue accent 0.25b))", .origin = since(
            .at_cue,
            "accent",
            24 * q + @divExact(q, 4),
        ), .want = "(- beat 24.25)" },
        .{ .expr = "(progress (start close) (end close) :outside clamp)", .origin = progress(
            16 * q,
            24 * q,
            .clamp,
        ), .want = "(clamp (/ (- beat 16) 8) 0 1)" },
        .{ .expr = "(progress (start close) (end close) :outside extend)", .origin = progress(
            16 * q,
            32 * q,
            .extend,
        ), .want = "(/ (- beat 16) 16)" },
    };
    for (cases) |c| {
        var origins = [_]doc.Origin{inExpr(c.expr, 0, c.origin)};
        const got = (try lowered(a, c.expr, &origins, 4, 4, &diags)).?;
        try testing.expectEqualStrings(c.want, got);
    }
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}

test "origins.lower: a tick past a beat is exact, and [6 8]'s beat is an eighth" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // One PACER tick past 16b: `[4 4]`'s divisor is 256 tempura ticks.
    const expr = "(since (start close))";
    var one = [_]doc.Origin{inExpr(expr, 0, since(.start, "close", 16 * q + 256))};
    const text = (try lowered(a, expr, &one, 4, 4, &diags)).?;
    try testing.expectEqualStrings("(- beat 16.00000555000555)", text);
    // …and `beat − N` is exactly 0 at that tick, through pacer's division.
    const tpb: f64 = 180_180;
    const n = try std.fmt.parseFloat(f64, text[8 .. text.len - 1]);
    try testing.expectEqual(@as(f64, @floatFromInt(16 * 180_180 + 1)) / tpb, n);

    // `[6 8]`: a pacer beat is 120120 ticks, and three of them are 3b.
    const sine = "(sin (since (start close)))";
    var three = [_]doc.Origin{inExpr(sine, 0, since(.start, "close", 3 * @divExact(q, 2)))};
    const six = (try lowered(a, sine, &three, 6, 8, &diags)).?;
    try testing.expectEqualStrings("(sin (- beat 3))", six);
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}

test "origins.lower: a string and a comment that spell the form are pacer's text, kept verbatim" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // A string that spells the form, and a comment that does, are pacer's
    // text — the loader kept the third spelling alone, and both survive
    // untouched.
    const expr = "(+ (pick \"(since (start close))\" beat) ; (since (start close))\n" ++
        "   (since (start close)))";
    const last = std.mem.lastIndexOf(u8, expr, "(since").?;
    var origins = [_]doc.Origin{inExpr(expr, last, since(.start, "close", 16 * q))};
    const got = (try lowered(a, expr, &origins, 4, 4, &diags)).?;
    try testing.expectEqualStrings(
        "(+ (pick \"(since (start close))\" beat) ; (since (start close))\n" ++
            "   (- beat 16))",
        got,
    );
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}

test "origins.lower: a progress that quantizes shut is origin_span and the lane is skipped" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // Two tempura ticks one apart quantize to ONE pacer tick, so the
    // window the document landed has no span on pacer's grid.
    const expr = "(progress (start close) (end close) :outside clamp)";
    var shut = [_]doc.Origin{inExpr(expr, 0, progress(16 * q, 16 * q + 1, .clamp))};
    try testing.expect((try lowered(a, expr, &shut, 4, 4, &diags)) == null);
    try testing.expectEqual(@as(usize, 1), diags.count(.origin_span));
    try testing.expectEqual(Diag.Severity.err, diags.items()[0].severity);
    try testing.expectEqual(@as(u32, 0), diags.items()[0].span.start);
    try testing.expectEqualStrings(
        "progress needs a window that opens before it closes",
        diags.items()[0].message,
    );
}

test "origins.lower: a lane whose origin the load dropped is not emitted" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // The loader dropped one origin (a dangling name, a reversed window):
    // the text still carries its form, so this lane must not be emitted —
    // pacer would refuse the score. The load diagnostic already said why,
    // so nothing is said here.
    const expr = "(+ (since (start close)) (since (start nowhere)))";
    var kept = [_]doc.Origin{inExpr(expr, 0, since(.start, "close", 16 * q))};
    var lane = testLane(expr, &kept);
    lane.origins_dropped = true;
    var mapper: pos.Mapper = .{ .mode = .{ .beats = .{ .n = 4, .d = 4 } } };
    try testing.expect((try lower(a, &lane, &mapper, &diags)) == null);
    try testing.expectEqual(@as(usize, 0), diags.items().len);

    // And with nothing kept at all, as a load that refused every form leaves it.
    var none = testLane(expr, &.{});
    none.origins_dropped = true;
    try testing.expect((try lower(a, &none, &mapper, &diags)) == null);

    // A value built by hand, whose span the expression does not hold, is
    // never lowered from a guess: the document's numbers come first, and
    // an origin placed past the text is not one.
    var stray = [_]doc.Origin{since(.start, "close", 16 * q)};
    stray[0].span = .{ .start = @intCast(expr.len + 1), .end = @intCast(expr.len + 9) };
    var hand = testLane(expr, &stray);
    try testing.expect((try lower(a, &hand, &mapper, &diags)) == null);

    // Nor one that sits before the expression.
    stray[0].span = .{ .start = 0, .end = 8 };
    hand.expr_span = .{ .start = 40, .end = @intCast(40 + expr.len) };
    try testing.expect((try lower(a, &hand, &mapper, &diags)) == null);
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}

test "origins.lower: several origins replace in expression order" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    const expr = "(+ (since (start close)) (since (end chorus)))";
    const second = std.mem.lastIndexOf(u8, expr, "(since").?;
    var origins = [_]doc.Origin{
        inExpr(expr, 0, since(.start, "close", 16 * q)),
        inExpr(expr, second, since(.end, "chorus", 47 * q)),
    };
    const got = (try lowered(a, expr, &origins, 4, 4, &diags)).?;
    try testing.expectEqualStrings("(+ (- beat 16) (- beat 47))", got);

    // Out of reading order is a value built by hand: nothing is emitted.
    std.mem.swap(doc.Origin, &origins[0], &origins[1]);
    try testing.expect((try lowered(a, expr, &origins, 4, 4, &diags)) == null);
}

test "origins.lower: an off-beat progress folds to exactly 0 and 1 at its ends" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    // Both ends one pacer tick past a beat — the brief's off-beat
    // window. The two ends are distinct pacer ticks, so the span is
    // positive, and the f64 arithmetic at each end is exact by
    // construction: the same `q2 − q1` the lowering spelled.
    const expr = "(progress (start close) (end close) :outside clamp)";
    var off = [_]doc.Origin{inExpr(expr, 0, progress(16 * q + 256, 24 * q + 512, .clamp))};
    const text = (try lowered(a, expr, &off, 4, 4, &diags)).?;
    try testing.expectEqualStrings(
        "(clamp (/ (- beat 16.00000555000555) 8.00000555000555) 0 1)",
        text,
    );
    const a_text = "16.00000555000555";
    const s_text = "8.00000555000555";
    const aa = try std.fmt.parseFloat(f64, a_text);
    const ss = try std.fmt.parseFloat(f64, s_text);
    const q1 = @as(f64, @floatFromInt(16 * 180_180 + 1)) / 180_180;
    const q2 = @as(f64, @floatFromInt(24 * 180_180 + 2)) / 180_180;
    try testing.expectEqual(@as(f64, 0), q1 - aa);
    try testing.expectEqual(@as(f64, 1), (q2 - aa) / ss);
}

test "origins.lower: a lane with no origins is the caller's old path" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    try testing.expect((try lowered(
        arena.allocator(),
        "(sin beat)",
        &.{},
        4,
        4,
        &diags,
    )) == null);
    try testing.expectEqual(@as(usize, 0), diags.items().len);
}
