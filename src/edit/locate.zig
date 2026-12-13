//! Where a `Doc` node's bytes are, in SJON's address vocabulary.
//!
//! Every node of a `Doc` carries the SPAN of the form it was read from
//! (`doc/Value.zig`), and every SJON edit action names its target as a
//! ROOT plus a PATH (`SJON/docs/LANGUAGE.md` §11.2, §11.3). This module
//! is the one join between the two: re-parse the document's source, walk
//! the tree once into SJON's own `Edit.NodeTable`, and answer "which
//! address holds the form whose span is this?".
//!
//! The join is a span match and not an identity: an address is where a
//! node is, not which node it is (§11.2), so a `Map` is only as current
//! as the tree it was built from. `apply` re-parses between actions, and
//! `plan` re-derives every address from the document it was handed —
//! nothing here survives an edit, and nothing is asked to.
//!
//! A form under a keyword IS a site (§11.2: a segment selects a
//! positional child by index or a kvpair's value by key), so `Map.at`
//! answers for a landmark token written inside a formula lane's `:expr`
//! as it does for a note: `["expr",1,0,0]`. WHAT addresses one is the
//! narrower fact. Every operation's targets — a lane, a note, a keyframe,
//! a section — are a positional child or a root all the way down, and
//! they edit a keyword's value through `set_keyword` on the form that
//! carries it. The two that descend THROUGH a keyword are the edits that
//! replace a LANDMARK TOKEN — `retarget`, and a landmark's `rename` —
//! whose `replace` lands wherever the author wrote it
//! (`ops_native.Ctx.siteOf`); for every other ask a keyword-nested node
//! is refused as not its target (`Ctx.where`).

const std = @import("std");
const sjon = @import("sjon");
const Diag = @import("../Diag.zig");
const value = @import("value.zig");

const testing = std.testing;

/// Only resource exhaustion. A span that names no node is `null`, not an
/// error: a stale span is a question with an answer.
pub const Error = error{OutOfMemory};

/// One step of a path: a positional child by INDEX, or a keyword's value
/// by KEY — the two spellings §11.2's grammar has, and no others.
pub const Step = union(enum) {
    index: u32,
    /// The keyword's own text, `at` or `expr`. Owned by whoever owns the
    /// path — a plan's arena, never the tree it was read from, whose
    /// string pool dies with the parse the addresses came from.
    key: []const u8,
};

/// A node's address: the root its path starts at, and the steps from
/// that root down to it (§11.2).
///
/// tempura's editable forms — a lane, a note, a keyframe, a clip, a
/// phrase's lane — are positional children all the way down, so their
/// paths are indexes alone and read exactly as they always did (`[]`,
/// `[2]`, `[1,0]`). A keyword step appears only in a path that descends
/// into a keyword's value, which — as this file's header says — is the
/// landmark token's `replace` alone.
pub const Site = struct {
    root: u32,
    path: []const Step,

    /// The `path` as the action grammar spells it — `[]`, `[2]`,
    /// `[1,0]`, `["expr",1,0,0]`: an index as a number and a keyword as
    /// a JSON string. Appends; the caller owns `out`.
    pub fn writePath(self: Site, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) Error!void {
        try out.append(gpa, '[');
        for (self.path, 0..) |step, i| {
            if (i > 0) try out.append(gpa, ',');
            switch (step) {
                .index => |n| try out.print(gpa, "{d}", .{n}),
                .key => |k| try value.string(gpa, out, k),
            }
        }
        try out.append(gpa, ']');
    }

    /// `self` with one more positional step. The new path is allocated
    /// from `gpa` and is the caller's: every caller in this part hands in
    /// a plan's arena and the path dies with the plan.
    ///
    /// The way an address is built where the `Doc` carries no span to
    /// match on: an inline dump's events and cells are not `Doc` nodes
    /// (a `Sequence` and a `Module` are values read OUT of the tree), so
    /// `ops_bound` walks the tree's own positional children and descends
    /// step by step — a `(midi/mtrk …)` root to its event, an `(it/module …)`
    /// root to a pattern, a row and an `(ev …)` cell.
    pub fn child(self: Site, gpa: std.mem.Allocator, index: u32) Error!Site {
        const path = try gpa.alloc(Step, self.path.len + 1);
        @memcpy(path[0..self.path.len], self.path);
        path[self.path.len] = .{ .index = index };
        return .{ .root = self.root, .path = path };
    }

    /// Whether the path descends through a keyword — a site only a
    /// landmark token's `replace` addresses (this file's header).
    pub fn throughKeyword(self: Site) bool {
        for (self.path) |step| {
            if (step == .key) return true;
        }
        return false;
    }

    /// Document order between two addresses: root, then path, a prefix
    /// before what extends it. The one total order every sequencing
    /// question here is asked in, and for two positional paths the order
    /// it always was. A keyword's value comes before a positional child
    /// at the same depth — the order a form is written in — so the order
    /// stays total where the two kinds of step meet.
    pub fn order(a: Site, b: Site) std.math.Order {
        if (a.root != b.root) return std.math.order(a.root, b.root);
        const n = @min(a.path.len, b.path.len);
        for (a.path[0..n], b.path[0..n]) |x, y| {
            const c = stepOrder(x, y);
            if (c != .eq) return c;
        }
        return std.math.order(a.path.len, b.path.len);
    }
};

fn stepOrder(x: Step, y: Step) std.math.Order {
    return switch (x) {
        .index => |a| switch (y) {
            .index => |b| std.math.order(a, b),
            .key => .gt,
        },
        .key => |a| switch (y) {
            .index => .lt,
            .key => |b| std.mem.order(u8, a, b),
        },
    };
}

/// A path copied into `arena`, the keywords' text with it. A plan owns
/// every byte its actions are sequenced by: `Map.at` reads a keyword from
/// a tree's string pool, and the tree is re-parsed between actions while
/// the plan lives on.
pub fn dupePath(arena: std.mem.Allocator, path: []const Step) Error![]const Step {
    const out = try arena.alloc(Step, path.len);
    for (path, out) |step, *slot| slot.* = switch (step) {
        .index => |i| .{ .index = i },
        .key => |k| .{ .key = try arena.dupe(u8, k) },
    };
    return out;
}

/// Free a path `Map.at` or `Site.child` allocated from `gpa` — each
/// keyword's text, then the steps. Nothing in this part calls it: every
/// path is a plan arena's and dies with the plan. It is the answer for a
/// caller that is not, where `gpa.free(path)` alone would leak the
/// keywords.
pub fn freePath(gpa: std.mem.Allocator, path: []const Step) void {
    for (path) |step| {
        if (step == .key) gpa.free(step.key);
    }
    gpa.free(path);
}

/// The positional children of a form, in order: element `i` is the node
/// the path step `i` names.
///
/// Positional counting skips the keyword pairs, which is SJON's own rule
/// (`Edit.nodeTable`'s `pushChildren`, §11.2) and the reason this cannot
/// be `formHeader(form).children` with a filter at each call site: a
/// `(row 2 (ev 1 …))` has the row NUMBER at step 0 and the cell at step
/// 1, and an off-by-one there addresses the wrong node rather than
/// failing.
///
/// Ownership: allocated with `gpa` and the caller's to free — every
/// caller in this part hands in a plan's arena. A node that is not a
/// form answers the STATIC empty slice `&.{}` instead; freeing that is
/// a zero-length free, a no-op, so a caller need not ask which it got.
/// The nodes index `tree`, which must outlive the slice's use.
pub fn positional(
    gpa: std.mem.Allocator,
    tree: *const sjon.Ast.Tree,
    form: sjon.Ast.NodeIndex,
) Error![]const sjon.Ast.NodeIndex {
    if (tree.tagOf(form) != .form) return &.{};
    var out: std.ArrayList(sjon.Ast.NodeIndex) = .empty;
    errdefer out.deinit(gpa);
    for (tree.formHeader(form).children) |child| {
        if (tree.tagOf(child) == .kvpair) continue;
        try out.append(gpa, child);
    }
    return out.toOwnedSlice(gpa);
}

/// A node, its address, and the slot it occupies in whatever holds it.
pub const Where = struct {
    /// The node's own address — the whole of the answer for a
    /// keyword-nested node, whose other two fields are positional facts
    /// about its LAST step and say nothing about the keyword above it.
    site: Site,
    /// The form that holds it, or null when the node IS a root — the
    /// root list is a container too, and its ops take an index alone
    /// (§11.3).
    parent: ?Site,
    /// The positional slot in `parent`, or the index in the document's
    /// root list when `parent` is null. `no_slot` when the node is a
    /// keyword's value: it holds no positional slot, and an operation
    /// that needs one is refused the node before it reads this
    /// (`ops_native.Ctx.where`).
    slot: u32,
};

/// The slot of a node that has none — a keyword's value. Never an index
/// in any form, so an action that carries it by mistake is refused by
/// the splice rather than landed on somebody else's child.
pub const no_slot: u32 = std.math.maxInt(u32);

/// Span → address, over one parse of one document.
///
/// Holds SJON's `Edit.NodeTable` — the pre-order table of every
/// addressable node with its parent link — and borrows the tree it was
/// built from.
pub const Map = struct {
    table: sjon.Edit.NodeTable,

    /// The table of `tree`'s addressable nodes, allocated with `gpa` and
    /// freed by `deinit`. The map BORROWS `tree` — every span and path
    /// it answers is a coordinate of that parse — so the tree must
    /// outlive it. (A keyword's text is the one thing copied out.)
    pub fn init(gpa: std.mem.Allocator, tree: *const sjon.Ast.Tree) Error!Map {
        // `nodeTable` fails only on allocation: its walk `try`s nothing
        // but its two lists' appends, over a tree already bounded.
        const table = sjon.Edit.nodeTable(gpa, tree) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        return .{ .table = table };
    }

    /// Frees the table. Every `Where` answered before stays valid: its
    /// path was allocated with the caller's own allocator, not here.
    pub fn deinit(self: *const Map) void {
        self.table.deinit();
    }

    /// The address of the node whose span is EXACTLY `span`, its path
    /// allocated from `gpa` and the caller's to free (a plan hands in its
    /// arena; `freePath` is the way for any other allocator). Null when
    /// no node has that span — a stale span, or a span of another
    /// document. A node under a keyword is answered like any other
    /// (`["expr",1,0,0]`); what a caller may DO with it is this file's
    /// header's rule, and `Where.slot` is `no_slot` for a keyword's value.
    ///
    /// Complexity: O(n · d) — one scan of the table, one walk up the
    /// parent links. Documents are a few hundred nodes and a plan asks a
    /// handful of times; a caller resolving thousands should index the
    /// table by span itself.
    pub fn at(self: *const Map, gpa: std.mem.Allocator, span: Diag.Span) Error!?Where {
        const row = self.rowOfSpan(span) orelse return null;
        return try self.whereOfRow(gpa, row);
    }

    /// The row whose span is exactly `span`. The first match in row
    /// order, which is pre-order: an outer node before an inner one.
    fn rowOfSpan(self: *const Map, span: Diag.Span) ?u32 {
        for (self.table.rows, 0..) |row, i| {
            if (row.span.start == span.start and row.span.end == span.end) return @intCast(i);
        }
        return null;
    }

    /// How many steps reach row `i` from its root: one per ancestor that
    /// is not the root itself.
    fn depthOf(self: *const Map, row_idx: u32) usize {
        var n: usize = 0;
        var cur: ?u32 = row_idx;
        while (cur) |at_row| {
            if (self.table.rows[at_row].seg != null) n += 1;
            cur = self.table.rows[at_row].parent;
        }
        return n;
    }

    fn whereOfRow(self: *const Map, gpa: std.mem.Allocator, row_idx: u32) Error!Where {
        // Filled from the root down, so the steps land in path order with
        // no reverse; every step is an index to begin with, so the
        // errdefer can free exactly the keywords that were copied.
        const path = try gpa.alloc(Step, self.depthOf(row_idx));
        @memset(path, .{ .index = 0 });
        errdefer freePath(gpa, path);

        var n = path.len;
        var cur: ?u32 = row_idx;
        while (cur) |at_row| {
            const row = self.table.rows[at_row];
            if (row.seg) |seg| {
                n -= 1;
                path[n] = switch (seg) {
                    .index => |i| .{ .index = i },
                    .key => |k| .{ .key = try gpa.dupe(u8, k) },
                };
            }
            cur = row.parent;
        }

        const root = self.table.rows[row_idx].root;
        if (path.len == 0) {
            return .{ .site = .{ .root = root, .path = path }, .parent = null, .slot = root };
        }
        const parent: Site = .{ .root = root, .path = path[0 .. path.len - 1] };
        const slot: u32 = switch (path[path.len - 1]) {
            .index => |i| i,
            .key => no_slot,
        };
        return .{ .site = .{ .root = root, .path = path }, .parent = parent, .slot = slot };
    }

    /// How many roots the document has — the append index for
    /// `insert_root`.
    pub fn rootCount(self: *const Map) u32 {
        var n: u32 = 0;
        for (self.table.rows) |row| {
            if (row.parent == null) n = @max(n, row.root + 1);
        }
        return n;
    }
};

// ---------------------------------------------------------------------------

const probe_source: [:0]const u8 =
    \\(timeline :title "impulsos")
    \\
    \\; the lane
    \\(lane :name flash :target flash
    \\  (note :at 0q :dur 0.5q :key 36)
    \\  (note :at 1q :dur 0.5q :key 60))
    \\(cue :name "bar 41" :at 40bar)
    \\
;

fn spanOfText(source: []const u8, needle: []const u8) Diag.Span {
    const at = std.mem.indexOf(u8, source, needle).?;
    return .{ .start = @intCast(at), .end = @intCast(at + needle.len) };
}

test "locate: a root's address is its index and an empty path" {
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, probe_source);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const cue = (try map.at(arena, spanOfText(probe_source, "(cue :name \"bar 41\" :at 40bar)"))).?;
    try testing.expectEqual(@as(u32, 2), cue.site.root);
    try testing.expectEqual(@as(usize, 0), cue.site.path.len);
    try testing.expect(cue.parent == null);
    try testing.expectEqual(@as(u32, 2), cue.slot);
    try testing.expectEqual(@as(u32, 3), map.rootCount());
}

test "locate: a lane's child is a positional slot under its root" {
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, probe_source);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const second = (try map.at(
        arena,
        spanOfText(probe_source, "(note :at 1q :dur 0.5q :key 60)"),
    )).?;
    try testing.expectEqual(@as(u32, 1), second.site.root);
    try expectPath(&.{.{ .index = 1 }}, second.site.path);
    try testing.expectEqual(@as(u32, 1), second.parent.?.root);
    try testing.expectEqual(@as(usize, 0), second.parent.?.path.len);
    try testing.expectEqual(@as(u32, 1), second.slot);
    try testing.expect(!second.site.throughKeyword());

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try second.site.writePath(gpa, &out);
    try testing.expectEqualStrings("[1]", out.items);
}

/// A path as a test spells it: the steps, in order. `expectEqual` on a
/// step would compare a keyword by POINTER, and a copied path is the
/// point of several of these.
fn expectPath(want: []const Step, got: []const Step) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expect(std.meta.activeTag(w) == std.meta.activeTag(g));
        switch (w) {
            .index => |i| try testing.expectEqual(i, g.index),
            .key => |k| try testing.expectEqualStrings(k, g.key),
        }
    }
}

/// The Tide proposal's `sea-time` lane, whose `:expr` names a landmark
/// inside a compound expression — the one place a document writes a
/// relation under a keyword.
const formula_lane: [:0]const u8 =
    \\(lane :name sea-time :kind formula :target seaBeat
    \\  :expr (+ 17 (since (start close))))
    \\
;

test "locate: a relation under a keyword has a site, spelled as SJON's path accepts" {
    // §11.2: a segment selects a positional child by index or a kvpair's
    // value by key. `:expr`'s value is reached by its key, and from there
    // the walk is positional — `(+ 17 …)`'s second child is the `(since …)`,
    // whose first child is the relation, whose first child is the token.
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, formula_lane);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const token = (try map.at(arena, spanOfText(formula_lane, "close"))).?;
    const under_expr = [_]Step{
        .{ .key = "expr" }, .{ .index = 1 }, .{ .index = 0 }, .{ .index = 0 },
    };
    try expectPath(&under_expr, token.site.path);
    try testing.expect(token.site.throughKeyword());
    // The keyword's text is the path's own, not the tree's: a plan
    // outlives the parse its addresses came from.
    try testing.expect(tree.source.ptr != token.site.path[0].key.ptr);
    // `parent` and `slot` are facts about the LAST step, which is
    // positional: the relation form, and its first child.
    try expectPath(&.{ .{ .key = "expr" }, .{ .index = 1 }, .{ .index = 0 } }, token.parent.?.path);
    try testing.expectEqual(@as(u32, 0), token.slot);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try token.site.writePath(gpa, &out);
    try testing.expectEqualStrings("[\"expr\",1,0,0]", out.items);

    // The relation form itself, and the expression that is the keyword's
    // value — which holds no positional slot.
    const relation = (try map.at(arena, spanOfText(formula_lane, "(start close)"))).?;
    try expectPath(&.{ .{ .key = "expr" }, .{ .index = 1 }, .{ .index = 0 } }, relation.site.path);
    const expr = (try map.at(arena, spanOfText(formula_lane, "(+ 17 (since (start close)))"))).?;
    try expectPath(&.{.{ .key = "expr" }}, expr.site.path);
    try testing.expect(expr.parent != null);
    try testing.expectEqual(no_slot, expr.slot);
    out.clearRetainingCapacity();
    try expr.site.writePath(gpa, &out);
    try testing.expectEqualStrings("[\"expr\"]", out.items);
}

test "locate: a keyframe's landmark is under its :at, three steps in" {
    // The same join on a lane's content: the keyframe is positional, its
    // `:at` is a keyword, the relation's landmark its first child. The
    // site a `retarget` — or a landmark's `rename` — replaces the token at.
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\(lane :name zoom :kind curve
        \\  (keyframe :at (start close) :value 1)
        \\  (keyframe :at (end close -1b) :value 2))
        \\
    ;
    var tree = try sjon.parse(gpa, source);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const last = std.mem.lastIndexOf(u8, source, "close").?;
    const token = (try map.at(arena, .{ .start = @intCast(last), .end = @intCast(last + 5) })).?;
    try expectPath(&.{ .{ .index = 1 }, .{ .key = "at" }, .{ .index = 0 } }, token.site.path);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try token.site.writePath(gpa, &out);
    try testing.expectEqualStrings("[1,\"at\",0]", out.items);
}

test "locate: a span no node carries is null, not an error" {
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, probe_source);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    try testing.expect((try map.at(scratch.allocator(), .{ .start = 3, .end = 7 })) == null);
}

test "locate: Site.order is document order, a prefix before what extends it" {
    const a: Site = .{ .root = 1, .path = &.{} };
    const b: Site = .{ .root = 1, .path = &.{.{ .index = 0 }} };
    const c: Site = .{ .root = 1, .path = &.{ .{ .index = 0 }, .{ .index = 3 } } };
    const d: Site = .{ .root = 2, .path = &.{} };

    try testing.expectEqual(std.math.Order.lt, Site.order(a, b));
    try testing.expectEqual(std.math.Order.lt, Site.order(b, c));
    try testing.expectEqual(std.math.Order.lt, Site.order(c, d));
    try testing.expectEqual(std.math.Order.eq, Site.order(a, a));
    try testing.expectEqual(std.math.Order.gt, Site.order(c, b));
}

test "locate: Site.order stays total where a keyword step meets an index" {
    // A keyword's value before a positional child at the same depth, two
    // keywords by their text, and a prefix first as ever — so a plan's
    // writes sort one way on every host.
    const lane: Site = .{ .root = 4, .path = &.{} };
    const expr: Site = .{ .root = 4, .path = &.{.{ .key = "expr" }} };
    const at: Site = .{ .root = 4, .path = &.{
        .{ .index = 0 }, .{ .key = "at" }, .{ .index = 0 },
    } };
    const until: Site = .{ .root = 4, .path = &.{
        .{ .index = 0 }, .{ .key = "until" }, .{ .index = 0 },
    } };
    const first: Site = .{ .root = 4, .path = &.{.{ .index = 0 }} };
    const token: Site = .{ .root = 4, .path = &.{
        .{ .index = 0 }, .{ .index = 1 }, .{ .index = 0 },
    } };

    const order = struct {
        fn lt(a: Site, b: Site) bool {
            return Site.order(a, b) == .lt;
        }
    }.lt;
    try testing.expect(order(lane, expr));
    try testing.expect(order(expr, first));
    try testing.expect(order(first, at));
    try testing.expect(order(at, until));
    try testing.expect(order(until, token));
    try testing.expectEqual(std.math.Order.eq, Site.order(at, at));
    try testing.expectEqual(std.math.Order.gt, Site.order(at, expr));
    // Two positional paths compare as they always did: by index.
    try testing.expect(order(first, token));
}

test "locate: a positional walk skips the keyword pairs, so a step is a step" {
    const gpa = testing.allocator;
    const source: [:0]const u8 =
        \\(it/module :title "bound"
        \\  (it/timing :speed 24)
        \\  (it/pattern 0 :rows 4
        \\    (row 2 (ev 1 "E-5" :ins 1))))
        \\
    ;
    var tree = try sjon.parse(gpa, source);
    defer tree.deinit();

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const module = tree.root[0];
    const kids = try positional(arena, &tree, module);
    // `:title` is not a step: the timing form is step 0 and the pattern
    // is step 1.
    try testing.expectEqual(@as(usize, 2), kids.len);

    const pattern = kids[1];
    const rows = try positional(arena, &tree, pattern);
    // The pattern's NUMBER is step 0 and the row is step 1.
    try testing.expectEqual(@as(usize, 2), rows.len);
    const cells = try positional(arena, &tree, rows[1]);
    try testing.expectEqual(@as(usize, 2), cells.len);
    try testing.expectEqualStrings("ev", tree.formHeader(cells[1]).head);

    const site = try (try (Site{ .root = 0, .path = &.{} }).child(arena, 1)).child(arena, 1);
    const cell = try site.child(arena, 1);
    try expectPath(&.{ .{ .index = 1 }, .{ .index = 1 }, .{ .index = 1 } }, cell.path);
    try testing.expect(!cell.throughKeyword());
}

test "locate: a path copied into an arena owns its keywords, and frees whole" {
    // The copy a plan keeps outlives the tree the keywords were read
    // from, and a path that is NOT an arena's frees without leaking the
    // keyword it copied.
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, formula_lane);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();

    const token = (try map.at(gpa, spanOfText(formula_lane, "close"))).?;
    defer freePath(gpa, token.site.path);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const copy = try dupePath(arena.allocator(), token.site.path);
    try expectPath(token.site.path, copy);
    try testing.expect(copy[0].key.ptr != token.site.path[0].key.ptr);
    try testing.expectEqualStrings("expr", copy[0].key);
}

test "locate: every allocation failure in Map.at is OutOfMemory, with nothing leaked" {
    // The one place `Map.at` copies bytes — a keyword step — is the one
    // place it can fail after allocating: at EVERY allocation index the
    // call fails with OutOfMemory and the allocator sees nothing left.
    const gpa = testing.allocator;
    var tree = try sjon.parse(gpa, formula_lane);
    defer tree.deinit();
    var map: Map = try .init(gpa, &tree);
    defer map.deinit();
    const span = spanOfText(formula_lane, "close");

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = map.at(failing.allocator(), span);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            const where = (try result).?;
            freePath(gpa, where.site.path);
            break;
        }
    }
}
