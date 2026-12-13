//! The transaction: operations applied IN ORDER, each one planned over the
//! document the step before it produced AND REOPENED from that document's
//! own text, and the whole committed only if every step's document opens.
//!
//! ## Why reopen
//!
//! An operation is a pure function of a document and an ask (`edit.zig`),
//! and two operations are not one operation: the second may name something
//! the first made — `close` renamed to `intake`, then `intake` moved to
//! stand after `chorus` — so it has to be planned over the document the
//! FIRST one produced. There is no model of that document to hand on: the
//! host applies the actions with SJON's structural editor and "the
//! document is what it says". So the text a step produced is LOADED again,
//! through the host's own loader, and the next step plans over what came
//! back — the Tide plan's "Reopen from serialized source". Nothing crosses
//! a step but the text.
//!
//! ## All or nothing
//!
//! The caller's text is never written. A step that cannot go through — an
//! ask that is not an operation, a plan the planner refused or the CLI's
//! load gate would not plan, a splice SJON refused, a document that does
//! not OPEN once the step is applied — stops the transaction, and the
//! answer says which step and why, with that step's own diagnostics. The
//! reopen is a RULE and not a reload for the other direction too: the wasm
//! plans over a document that loaded with errors (`host.zig`'s ruling), an
//! edit can repair one, and it is what comes BACK that decides.
//!
//! ## The loader is the host's
//!
//! `src/edit/` reads no file and preloads no schema (plan 12), so the one
//! thing the loop cannot do for itself is open a document. A host hands a
//! `Loader`: a context and one function answering an OWNED `doc.Result`.
//! The CLI hands its `loadDocFrom` (the schema and a store rooted at the
//! document's own directory), the wasm its preloaded schema and its
//! one-entry anchor table, this part's tests `test_support.zig`'s.
//!
//! ## One level of undo
//!
//! What a committed transaction remembers is a `History`: the text it
//! started from, and the revisions either side of it. `undo` hands that
//! text back ONLY while the document is still at the revision the
//! transaction left it at — the check and the answer in one call, so no
//! host can restore on a stale check. Past that it answers null, and the
//! host says `plan_stale` (`revision.zig`). There is no STACK: one
//! revision-checked step back per transaction, and a host that wants to go
//! further keeps the records (`tempura edit --record`), one per
//! transaction, as it always kept its text history.

const std = @import("std");

const Diag = @import("../Diag.zig");
const doc = @import("../doc/doc.zig");

const apply_file = @import("apply.zig");
const host = @import("host.zig");
const plan_file = @import("Plan.zig");
const revision_file = @import("revision.zig");
const scan_file = @import("scan.zig");

const Allocator = std.mem.Allocator;
const Applied = apply_file.Applied;

/// Only resource exhaustion, the part-wide rule: every way a transaction
/// can be refused is an answer.
pub const Error = error{OutOfMemory};

/// A document's revision, under the part's own name.
pub const revision = revision_file.revision;

// ---------------------------------------------------------------------------
// The loader
// ---------------------------------------------------------------------------

/// How the transaction opens a document: the HOST's loader behind a
/// vtable, because `src/edit/` loads nothing itself (the header).
///
/// `load` answers a `doc.Result` that the call's `gpa` owns — allocated
/// with it, every arena in it drawn from it — and that the TRANSACTION
/// frees (`Result.deinit`, then the result itself) when it is done with
/// the document. It is asked for the document a step PRODUCED, so its
/// `source` is never the caller's text; what it reads on the side — the
/// schema, the anchor's bytes, a directory — is `ctx`'s to know. A
/// document that does not load clean is still a `Result` with its report
/// in `diags`; only an allocation fails the call.
pub const Loader = struct {
    ctx: *const anyopaque,
    load: *const fn (ctx: *const anyopaque, gpa: Allocator, source: [:0]const u8) Error!*doc.Result,

    /// One load.
    pub fn open(self: Loader, gpa: Allocator, source: [:0]const u8) Error!*doc.Result {
        return self.load(self.ctx, gpa, source);
    }
};

/// Which load errors a step is refused over BEFORE it is planned: the
/// existing ruling, each host passing its own (`host.zig`'s header). The
/// CLI will not plan over a document whose load said certain things; the
/// wasm plans over whatever loaded, as it always has. Either way the
/// document a step PRODUCES has to open with no error at all.
pub const Gate = enum { none, cli };

/// Free a document `Loader.open` answered.
fn close(gpa: Allocator, opened: *doc.Result) void {
    opened.deinit();
    gpa.destroy(opened);
}

// ---------------------------------------------------------------------------
// The outcome
// ---------------------------------------------------------------------------

/// What `run` answers: a document to install, or the document as it was.
pub const Outcome = union(enum) {
    /// Every operation was applied and the document it produced opened.
    done: Done,
    /// The document is exactly as it was. `step` is the operation that
    /// stopped the transaction.
    refused: Refused,

    /// Frees whichever of the two it holds; the value is spent.
    pub fn deinit(self: *Outcome) void {
        switch (self.*) {
            .done => |*d| d.deinit(),
            .refused => |*r| r.deinit(),
        }
        self.* = undefined;
    }
};

/// A committed transaction. The caller's text was never touched, so
/// installing `text` — and nothing else — is what commits it.
pub const Done = struct {
    /// The document the LAST operation produced, opened and found clean.
    text: [:0]u8,
    /// The revision of the text the transaction started from.
    before: [64]u8,
    /// The revision of `text`.
    after: [64]u8,
    /// Every step's warnings and notes, in step order — what a host
    /// reports the way it reports a plan's warnings. A step's spans index
    /// the document THAT step planned over, which for a later step is a
    /// text the host never shows.
    notes: Diag.List,
    arena: std.heap.ArenaAllocator,

    /// Frees the text and the notes; the value is spent.
    pub fn deinit(self: *Done) void {
        self.arena.deinit();
        self.notes.deinit();
        self.* = undefined;
    }

    /// What to remember so this transaction can be undone: the text it
    /// started from, copied, beside the two revisions. A host that commits
    /// keeps this INSTEAD of a text history of its own for one step.
    pub fn history(self: *const Done, gpa: Allocator, before_text: []const u8) Error!History {
        return History.init(gpa, before_text, self.before, self.after);
    }
};

/// What stopped a refused step.
pub const Why = enum {
    /// The ask was not an operation at all. Its diagnostics' spans index
    /// the OPERATION's text and never the document's.
    not_an_op,
    /// The planner refused it: an empty action list and a diagnostic.
    plan,
    /// The load gate would not plan over the document as it stood. Its
    /// diagnostics are that document's own load report. Only step 0 can be
    /// stopped this way: every later document opened with no error.
    gated,
    /// SJON refused the splice.
    splice,
    /// The document the step produced did not open: it carries an
    /// error-severity diagnostic. Its diagnostics are the reopened
    /// document's report, whose spans index THAT text.
    did_not_open,
    /// `expect` is not the revision of the document in hand. Step 0, and
    /// nothing was loaded or planned.
    stale,

    /// In a sentence a host can finish with "at step N of M".
    pub fn says(self: Why) []const u8 {
        return switch (self) {
            .not_an_op => "is not an operation",
            .plan => "was refused",
            .gated => "was not planned: the document has errors an edit cannot be planned over",
            .splice => "could not be spliced",
            .did_not_open => "produced a document that does not open",
            .stale => "was asked of a document at another revision",
        };
    }
};

/// A refused transaction: the document is exactly as it was.
pub const Refused = struct {
    /// The operation that stopped it, from 0.
    step: usize,
    /// Which of the ways it stopped.
    why: Why,
    /// The diagnostics that stopped it — the ask's, the plan's, the
    /// splice's, or a document's report, as `why` says.
    diags: Diag.List,

    /// Frees the report; the value is spent.
    pub fn deinit(self: *Refused) void {
        self.diags.deinit();
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// The loop
// ---------------------------------------------------------------------------

/// What a step is run under.
pub const Options = struct {
    /// The host's loader: the reopen goes through it, and so does step 0's
    /// document when the caller hands none.
    loader: Loader,
    /// The document `source` already loaded, when the caller holds it —
    /// the CLI's, the wasm's live one, a fixture's. Step 0 plans over it
    /// and no load is repeated; null loads it through `loader`.
    opened: ?*doc.Result = null,
    /// The revision `source` must have, when the caller was told one. Any
    /// other document is `stale` before a byte is read.
    expect: ?[64]u8 = null,
    gate: Gate = .none,
};

/// Run `ops` — operation JSON texts in the `--op` grammar, in order — over
/// the document `source` is, as ONE transaction.
///
/// Each step plans over the CURRENT document, refuses an ask that is not an
/// operation, applies the gate the host asked for, refuses a plan that is
/// not committable, applies the plan, and REOPENS the text the step
/// produced through `options.loader`; a reopened document that carries any
/// error-severity diagnostic stops the transaction there. Step 0's
/// document is `options.opened`, or the loader's.
///
/// An empty `ops` is the HOST's usage error (the CLI says so, the wasm
/// answers a bad call): it is asserted here and never diagnosed.
///
/// The answer is backed by `gpa`, borrows nothing of the caller's, and
/// `Outcome.deinit` frees it. On `done` the caller installs `text` and
/// nothing else was ever written; on `refused` the caller's text is still
/// its document.
pub fn run(
    gpa: Allocator,
    source: [:0]const u8,
    ops: []const []const u8,
    options: Options,
) Error!Outcome {
    std.debug.assert(ops.len > 0);

    const before = revision(source);
    if (options.expect) |want| {
        if (!std.mem.eql(u8, &want, &before)) return staleOutcome(gpa, want, before);
    }

    // The document step 0 plans over: the caller's, or the loader's.
    var progress: Progress = .{
        .gpa = gpa,
        .options = options,
        .current = options.opened orelse try options.loader.open(gpa, source),
        .owned = options.opened == null,
        .text = source,
        .notes = .init(gpa),
    };
    // On every way out: `finish` empties the answer's share before this runs.
    defer progress.deinit();
    for (ops, 0..) |op_json, step| {
        if (try progress.advance(op_json, step)) |refused| return refused;
    }
    return finish(before, &progress);
}

/// What the loop carries from one step to the next, so that `run` is the
/// loop and nothing else: the document in hand and who owns it, the text
/// the next step plans over beside the `Applied` that owns it, and the
/// notes of every step so far.
const Progress = struct {
    gpa: Allocator,
    options: Options,
    /// The document the next step plans over. Step 0's is the caller's
    /// when they handed one (`Options.opened`), and is borrowed then; every
    /// later one is the reopen of the step before, and the loop's.
    current: *doc.Result,
    owned: bool,
    text: [:0]const u8,
    /// The last step's `Applied`, which owns `text`. The one before it is
    /// freed as soon as there is a new one, so two documents are alive at
    /// the most, not one per step.
    held: ?Applied = null,
    notes: Diag.List,

    /// Frees everything — the document in hand, the text and the notes.
    /// After `finish` that is the last step's reopened document alone.
    fn deinit(self: *Progress) void {
        if (self.held) |*h| h.deinit();
        if (self.owned) close(self.gpa, self.current);
        self.notes.deinit();
        self.* = undefined;
    }

    /// One step, planned over the document in hand: the ask is planned,
    /// the host's gate applied, the plan spliced, and the text it produced
    /// REOPENED. Null when the step went through and the next step's
    /// document is in hand; the refusal that stopped the transaction when
    /// it did not.
    fn advance(self: *Progress, op_json: []const u8, step: usize) Error!?Outcome {
        const gpa = self.gpa;
        const current = self.current;
        var planned = try host.planJson(gpa, &current.doc, self.text, &current.map, op_json);
        defer planned.deinit();
        const plan = switch (planned) {
            .not_an_op => |*reasons| return try refuse(gpa, step, .not_an_op, reasons.items()),
            .plan => |*p| p,
        };
        if (self.options.gate == .cli and host.anyBlocksEdit(current.diags.items()))
            return try refuse(gpa, step, .gated, current.diags.items());
        if (!plan.committable()) return try refuse(gpa, step, .plan, plan.diags.items());
        for (plan.diags.items()) |d| {
            if (d.severity != .err) try self.notes.extend(&.{d});
        }

        var applied = try apply_file.apply(gpa, self.text, plan);
        var applied_mine = true;
        defer if (applied_mine) applied.deinit();
        if (applied.diags.hasErrors()) return try refuse(gpa, step, .splice, applied.diags.items());

        // Reopen from serialized source: the next step's document is what
        // the host's loader makes of the text this step wrote — and it has
        // to open clean, or nothing of the transaction stands.
        const next = try self.options.loader.open(gpa, applied.text);
        var next_mine = true;
        defer if (next_mine) close(gpa, next);
        if (next.diags.hasErrors()) return try refuse(gpa, step, .did_not_open, next.diags.items());

        if (self.owned) close(gpa, self.current);
        self.current = next;
        self.owned = true;
        next_mine = false;
        if (self.held) |*h| h.deinit();
        self.held = applied;
        applied_mine = false;
        self.text = applied.text;
        return null;
    }
};

/// The committed answer: the last step's document, the notes of every step
/// and the two revisions — with the loop's cleanup left holding nothing of
/// it. The last step's `Applied` is there because `ops` is not empty.
fn finish(before: [64]u8, progress: *Progress) Outcome {
    const gpa = progress.gpa;
    var last = progress.held.?;
    progress.held = null;
    last.diags.deinit();
    // The notes are the answer's now: an empty list is left behind, so the
    // loop's cleanup frees nothing twice.
    const notes = progress.notes;
    progress.notes = .init(gpa);
    return .{ .done = .{
        .text = last.text,
        .before = before,
        .after = revision(last.text),
        .notes = notes,
        .arena = last.arena,
    } };
}

/// The answer that leaves the document as it was: `why` stopped `step`,
/// with a COPY of the report that said so — the plan, the splice and the
/// reopened document are all gone by the time a host reads it.
fn refuse(gpa: Allocator, step: usize, why: Why, report: []const Diag.Diagnostic) Error!Outcome {
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    try diags.extend(report);
    return .{ .refused = .{ .step = step, .why = why, .diags = diags } };
}

/// `expect` against another document: step 0, one `plan_stale`, nothing read.
fn staleOutcome(gpa: Allocator, made_against: [64]u8, found: [64]u8) Error!Outcome {
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();
    try revision_file.sayStale(&diags, "this edit", made_against, found);
    return .{ .refused = .{ .step = 0, .why = .stale, .diags = diags } };
}

// ---------------------------------------------------------------------------
// The payload
// ---------------------------------------------------------------------------

/// A transaction's payload, read: what a host hands `run`.
pub const Ask = struct {
    /// Each operation's own JSON, borrowed from the payload it was read
    /// from — verbatim, so a complaint about one spans what the host
    /// wrote. The array is `gpa`'s; `deinit` frees it.
    ops: []const []const u8,
    /// The revision the document must be at, when the payload states one.
    expect: ?[64]u8,

    /// Free the array. The operation texts are the payload's.
    pub fn deinit(self: *Ask, gpa: Allocator) void {
        gpa.free(self.ops);
        self.* = undefined;
    }
};

/// What `readAsk` answers: the ask, or why the bytes are not one.
pub const Read = union(enum) {
    ask: Ask,
    /// The payload is not a transaction's. Static text, for a host to put
    /// in its own usage message or refuse as a bad call.
    bad: []const u8,
};

/// Read a transaction's payload — the two spellings its hosts have:
///
///   * a JSON ARRAY of operations, `[{…}, {…}]` — the CLI's `--ops`;
///   * the OBJECT `{"ops": […], "revision": "<64 hex>"}` — the wasm's
///     payload, whose `"revision"` is optional and is `Options.expect`.
///
/// A scan and not a parse (`scan.zig`): each operation's bytes are handed
/// on verbatim for `Op.fromJson` to read and to complain about, with a
/// span, when the transaction reaches that step. What is refused HERE is
/// the payload that is not one at all — not an array or that object, an
/// empty array, bytes after it, a `"revision"` that is not 64 hex digits —
/// before anything is loaded: a usage error for the CLI, a bad call for
/// the wasm.
pub fn readAsk(gpa: Allocator, payload: []const u8) Error!Read {
    const scan: scan_file.Scan = .{ .src = payload };
    const first = scan.skipWs(0);
    if (first >= payload.len) return .{ .bad = "it is empty" };
    if (payload[first] == '[') {
        const end = scan.valueEnd(first) orelse return .{ .bad = "its array is not closed" };
        if (scan.skipWs(end) != payload.len) return .{ .bad = "there are bytes after its array" };
        const ops = try opsOf(gpa, payload[first..end]);
        return switch (ops) {
            .items => |items| .{ .ask = .{ .ops = items, .expect = null } },
            .bad => |why| .{ .bad = why },
        };
    }
    if (payload[first] != '{') return .{ .bad = "it is neither a JSON array of operations nor " ++
        "the object {\"ops\": […], \"revision\": …}" };
    return objectAsk(gpa, scan, first);
}

const Ops = union(enum) { items: []const []const u8, bad: []const u8 };

/// One element of `array`, whose own `[…]` is closed, as a walk over it
/// reaches `at`: the element's bytes and where the next one opens, the
/// array's end, or why the bytes are not an array of values.
const Element = union(enum) {
    one: struct { bytes: []const u8, next: usize },
    end,
    bad: []const u8,
};

fn element(array: []const u8, at: usize) Element {
    const scan: scan_file.Scan = .{ .src = array };
    if (at >= array.len) return .{ .bad = "its array is not closed" };
    if (array[at] == ']') return .end;
    const end = scan.valueEnd(at) orelse return .{ .bad = "an operation is a JSON value" };
    const after = scan.skipWs(end);
    if (after >= array.len) return .{ .bad = "its array is not closed" };
    if (array[after] == ']') return .{ .one = .{ .bytes = array[at..end], .next = after } };
    if (array[after] != ',') return .{ .bad = "an operation is followed by `,` or `]`" };
    return .{ .one = .{ .bytes = array[at..end], .next = scan.skipWs(after + 1) } };
}

/// The elements of `array`, whose own `[…]` is closed: each one's byte
/// range, in one allocation of exactly their number. Empty is not a
/// transaction.
///
/// Two passes and no list that grows, on purpose. The same walk counts the
/// elements and then fills the array; a list appended to as it reads
/// carries the allocator's growth machinery with it, and that is a copy
/// of itself at every place the reader is inlined into.
fn opsOf(gpa: Allocator, array: []const u8) Error!Ops {
    const scan: scan_file.Scan = .{ .src = array };
    const start = scan.skipWs(1);
    var count: usize = 0;
    var at = start;
    while (true) {
        // Bounded by the array's own bytes: an iteration keeps one element
        // and moves past it, or answers.
        switch (element(array, at)) {
            .end => break,
            .bad => |why| return .{ .bad = why },
            .one => |one| {
                count += 1;
                at = one.next;
            },
        }
    }
    if (count == 0) return .{ .bad = "an empty array is not a transaction" };
    const items = try gpa.alloc([]const u8, count);
    at = start;
    for (items) |*slot| {
        const one = switch (element(array, at)) {
            .one => |one| one,
            // The walk above counted exactly these before the array's end.
            else => unreachable,
        };
        slot.* = one.bytes;
        at = one.next;
    }
    return .{ .items = items };
}

/// The object spelling over the object opening at `open`: `"ops"` once,
/// `"revision"` once, nothing else, either order.
fn objectAsk(gpa: Allocator, scan: scan_file.Scan, open: usize) Error!Read {
    const src = scan.src;
    var it = scan.members(open) orelse return .{ .bad = "its object is not closed" };
    if (scan.skipWs(it.end) != src.len) return .{ .bad = "there are bytes after its object" };
    var found: ?[]const []const u8 = null;
    var expect: ?[64]u8 = null;
    while (true) {
        // Bounded by the object's own bytes: an iteration consumes one
        // member and moves past it, or answers.
        const next = it.next() orelse break;
        const one = switch (next) {
            .member => |m| m,
            .bad => return undone(gpa, found, "its members do not read as `\"key\": value`"),
        };
        if (std.mem.eql(u8, one.key, "ops")) {
            if (found != null) return undone(gpa, found, "it states \"ops\" twice");
            if (one.value.len < 2 or one.value[0] != '[')
                return .{ .bad = "\"ops\" is a JSON array of operations" };
            const ops = try opsOf(gpa, one.value);
            found = switch (ops) {
                .items => |items| items,
                .bad => |why| return .{ .bad = why },
            };
        } else if (std.mem.eql(u8, one.key, "revision")) {
            if (expect != null) return undone(gpa, found, "it states \"revision\" twice");
            const stated = scan_file.plainString(one.value) orelse
                return undone(gpa, found, "\"revision\" is a string of 64 hex digits");
            expect = revision_file.parseRevision(stated) orelse
                return undone(gpa, found, "\"revision\" is a string of 64 hex digits");
        } else return undone(gpa, found, "it carries a member other than \"ops\" and \"revision\"");
    }
    const ops = found orelse return .{ .bad = "it names no \"ops\"" };
    return .{ .ask = .{ .ops = ops, .expect = expect } };
}

/// `.bad`, letting go of an `"ops"` array an earlier member already read.
fn undone(gpa: Allocator, ops: ?[]const []const u8, why: []const u8) Read {
    if (ops) |items| gpa.free(items);
    return .{ .bad = why };
}

// ---------------------------------------------------------------------------
// Undo
// ---------------------------------------------------------------------------

/// What one committed transaction remembers: the text it started from,
/// and the revisions either side of it. One level — a host that wants a
/// stack keeps its own (`tempura edit --record`).
pub const History = struct {
    text: [:0]u8,
    /// The revision of `text`.
    before: [64]u8,
    /// The revision of the document the transaction left behind.
    after: [64]u8,
    arena: std.heap.ArenaAllocator,

    /// Remember a transaction that started from `text`. The text is
    /// COPIED — a record read off disk is not sentinel-terminated, and
    /// need not be; the copy is — and the caller's is its own. The answer
    /// is backed by `gpa`, borrows nothing, and `deinit` frees it.
    pub fn init(
        gpa: Allocator,
        text: []const u8,
        before: [64]u8,
        after: [64]u8,
    ) Error!History {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const kept = try arena.allocator().dupeZ(u8, text);
        return .{ .text = kept, .before = before, .after = after, .arena = arena };
    }

    /// Frees the text; the value is spent.
    pub fn deinit(self: *History) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Whether `text` really is the document `before` names. A history a
    /// host WROTE and read back can fail this — a record truncated, or
    /// edited by hand — and restoring it would be restoring a document
    /// nobody committed. One owner for the check every host makes.
    pub fn intact(self: *const History) bool {
        return std.mem.eql(u8, &self.before, &revision(self.text));
    }
};

/// What `undo` answers: the document as it was before the transaction.
pub const Undo = struct {
    text: [:0]u8,
    arena: std.heap.ArenaAllocator,

    /// Frees the text; the value is spent.
    pub fn deinit(self: *Undo) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// The document `history`'s transaction started from — ONLY if `current`
/// is still the document that transaction left behind.
///
/// The check and the answer are one call on purpose: a host that could ask
/// "is it current?" and then restore would have a gap between the two in
/// which the document moves, and the gap is where a stale restore lives.
/// When `current` is at any other revision the answer is null and nothing
/// can be restored; the host says `plan_stale`, naming `history.after` and
/// `revision(current)` (`revision.sayStale`). An answer is a COPY, backed
/// by `gpa`, so the history may be released while the text is installed.
pub fn undo(gpa: Allocator, history: *const History, current: []const u8) Error!?Undo {
    if (!std.mem.eql(u8, &history.after, &revision(current))) return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    return .{ .text = try arena.allocator().dupeZ(u8, history.text), .arena = arena };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const support = @import("test_support.zig");

const rename_close =
    "{\"op\":\"rename\",\"what\":\"section\",\"from\":\"close\",\"to\":\"intake\"}";
const reorder_intake =
    "{\"op\":\"reorder\",\"what\":\"section\",\"name\":\"intake\",\"after\":\"chorus\"}";
const rename_again = "{\"op\":\"rename\",\"what\":\"section\",\"from\":\"intake\",\"to\":\"door\"}";
const resolves_nothing = "{\"op\":\"retime\",\"sel\":{\"lanes\":[\"nope\"]},\"delta\":1}";
const tide_ops = [_][]const u8{ rename_close, reorder_intake };
const proposed_rev = "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3";

/// The Tide proposal, loaded, with a loader behind it: the document the
/// acceptance's third row is one transaction over.
const Tide = struct {
    source: [:0]u8,
    fx: support.Fixture,
    opener: support.Opener,

    fn init(gpa: Allocator) !Tide {
        const source = try support.readRepo(gpa, support.tide_proposal);
        errdefer gpa.free(source);
        var fx = try support.Fixture.init(gpa, source);
        errdefer fx.deinit();
        const opener = try support.Opener.init(gpa);
        return .{ .source = source, .fx = fx, .opener = opener };
    }

    fn deinit(self: *Tide) void {
        const gpa = self.fx.gpa;
        self.opener.deinit();
        self.fx.deinit();
        gpa.free(self.source);
    }

    /// `run`'s options: over the fixture's own document, or loading afresh.
    fn options(self: *Tide, fresh: bool) Options {
        return .{ .loader = self.opener.loader(), .opened = if (fresh) null else &self.fx.loaded };
    }

    /// The document `ops` leave, planned and applied one after another by
    /// hand — each reopened with the fixture's clean-document assertion.
    /// The caller frees.
    fn byHand(self: *const Tide, gpa: Allocator, ops: []const []const u8) ![:0]u8 {
        var text: [:0]const u8 = self.source;
        var owned: ?[:0]u8 = null;
        for (ops) |op_json| {
            var fx = try support.Fixture.init(gpa, text);
            defer fx.deinit();
            var planned = try host.planJson(gpa, fx.doc_(), text, &fx.loaded.map, op_json);
            defer planned.deinit();
            try testing.expect(planned.plan.committable());
            var applied = try apply_file.apply(gpa, text, &planned.plan);
            defer applied.deinit();
            try testing.expect(!applied.diags.hasErrors());
            const next = try gpa.dupeZ(u8, applied.text);
            if (owned) |old| gpa.free(old);
            owned = next;
            text = next;
        }
        return owned orelse try gpa.dupeZ(u8, self.source);
    }
};

/// `run` over the proposal, through the fixture's own document and loader:
/// the call every transaction test makes.
fn transact(tide: *Tide, ops: []const []const u8) Error!Outcome {
    return run(tide.fx.gpa, tide.source, ops, tide.options(false));
}

/// `op` applied to `text` by hand, reopened: the document it leaves. The
/// caller frees.
fn oneStep(gpa: Allocator, text: [:0]const u8, op_json: []const u8) ![:0]u8 {
    var fx = try support.Fixture.init(gpa, text);
    defer fx.deinit();
    var planned = try host.planJson(gpa, fx.doc_(), text, &fx.loaded.map, op_json);
    defer planned.deinit();
    try testing.expect(planned.plan.committable());
    var applied = try apply_file.apply(gpa, text, &planned.plan);
    defer applied.deinit();
    try testing.expect(!applied.diags.hasErrors());
    return gpa.dupeZ(u8, applied.text);
}

test "Plan.revision: a plan carries the revision of the text it was made against; a list read back carries none" {
    const gpa = testing.allocator;
    var fx = try support.Fixture.init(gpa, support.native);
    defer fx.deinit();

    var planned = try host.planJson(gpa, fx.doc_(), fx.source, &fx.loaded.map, resolves_nothing);
    defer planned.deinit();
    try testing.expectEqual(revision(fx.source), planned.plan.revision);
    // …a refused plan too, and a plan made through the lower entry.
    var tree = try @import("sjon").parse(gpa, fx.source);
    defer tree.deinit();
    var direct = try @import("ops_bound.zig").plan(gpa, fx.doc_(), &tree, .{ .retime = .{
        .sel = .{ .lanes = &.{"flash"} },
        .delta = 46126080,
    } });
    defer direct.deinit();
    try testing.expect(direct.committable());
    try testing.expectEqual(revision(fx.source), direct.revision);

    // A list read back out of text names addresses and no document.
    var back = try plan_file.fromActionsJson(gpa, "[]\n");
    defer back.deinit();
    try testing.expectEqual(revision_file.unstated, back.revision);
}

test "transaction: the Tide proposal's close is renamed and reordered as ONE transaction" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();
    const renamed = try support.readRepo(gpa, "src/cli/testdata/tide-renamed.sjon");
    defer gpa.free(renamed);
    const committed = try support.readRepo(gpa, "corpus/tide-rename-close-proposed/doc.sjon");
    defer gpa.free(committed);
    const hand = try tide.byHand(gpa, &tide_ops);
    defer gpa.free(hand);
    const first = try tide.byHand(gpa, tide_ops[0..1]);
    defer gpa.free(first);
    // Step 0's own document, pinned: the rename's (`edit-tide-rename`).
    try testing.expectEqualStrings(renamed, first);

    // Over the fixture's document, and over a fresh load: one answer.
    for ([_]bool{ false, true }) |fresh| {
        var outcome = try run(gpa, tide.source, &tide_ops, tide.options(fresh));
        defer outcome.deinit();
        try testing.expect(outcome == .done);
        const done = &outcome.done;

        // What the two plans give one after another by hand, each over the
        // document the one before produced…
        try testing.expectEqualStrings(hand, done.text);
        // …which is the corpus case's own document.
        try testing.expectEqualStrings(committed, done.text);
        // The declarations read wide, chorus, intake, and every reference
        // followed: nothing of `close` is left.
        const wide = std.mem.indexOf(u8, done.text, "(section :name wide").?;
        const chorus = std.mem.indexOf(u8, done.text, "(section :name chorus").?;
        const intake = std.mem.indexOf(u8, done.text, "(section :name intake").?;
        try testing.expect(wide < chorus and chorus < intake);
        try testing.expect(std.mem.indexOf(u8, done.text, "close") == null);

        // The two revisions are the two documents', and the caller's text
        // was never written.
        try testing.expectEqualStrings(proposed_rev, &done.before);
        try testing.expectEqual(revision(hand), done.after);
        try testing.expect(!std.mem.eql(u8, &done.before, &done.after));
        try testing.expectEqualStrings(proposed_rev, &revision(tide.source));

        // It validates clean: loaded again, nothing is wrong with it…
        const reopened = try tide.opener.open(gpa, done.text);
        defer support.Opener.release(gpa, reopened);
        try testing.expect(!reopened.diags.hasErrors());
        // …and says nothing: neither step of this transaction warns.
        try testing.expectEqual(@as(usize, 0), done.notes.items().len);
    }
}

/// Two sections, each led by a comment: a `reorder` of either loses one
/// and says so — two steps, two warnings.
const led: [:0]const u8 =
    \\(timeline :title "led" :length 4bar)
    \\(tempo-point :at 0q :qpm 120)
    \\(meter-point :at 0bar :sig [4 4])
    \\
    \\; where a opens
    \\(section :name a :at 0b :dur 1b)
    \\
    \\; where b opens
    \\(section :name b :at 2b :dur 1b)
    \\
;

test "transaction: every step's warnings come back, in step order, and stop nothing" {
    const gpa = testing.allocator;
    var fx = try support.Fixture.init(gpa, led);
    defer fx.deinit();
    var opener = try support.Opener.init(gpa);
    defer opener.deinit();
    const ops = [_][]const u8{
        "{\"op\":\"reorder\",\"what\":\"section\",\"name\":\"a\",\"after\":\"b\"}",
        "{\"op\":\"reorder\",\"what\":\"section\",\"name\":\"b\",\"after\":\"a\"}",
    };
    var outcome = try run(
        gpa,
        fx.source,
        &ops,
        .{ .loader = opener.loader(), .opened = &fx.loaded },
    );
    defer outcome.deinit();
    try testing.expect(outcome == .done);
    try testing.expectEqual(@as(usize, 2), outcome.done.notes.count(.edit_trivia_lost));
    for (outcome.done.notes.items()) |note| try testing.expectEqual(.warning, note.severity);
    // Both went through: the second move put `b` behind `a`.
    const a = std.mem.indexOf(u8, outcome.done.text, "(section :name a").?;
    const b = std.mem.indexOf(u8, outcome.done.text, "(section :name b").?;
    try testing.expect(a < b);
}

test "transaction: the second step plans over the FIRST step's document, and not the caller's" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();

    // The same two operations the other way round: `intake` is a name the
    // rename has not made yet, so step 0 cannot find it.
    var backwards = try transact(&tide, &.{ reorder_intake, rename_close });
    defer backwards.deinit();
    try testing.expect(backwards == .refused);
    try testing.expectEqual(@as(usize, 0), backwards.refused.step);
    try testing.expectEqual(Why.plan, backwards.refused.why);
    try testing.expect(backwards.refused.diags.hasErrors());

    // …and alone, neither second operation is possible over the proposal…
    for ([_][]const u8{ reorder_intake, rename_again }) |alone| {
        var outcome = try run(gpa, tide.source, &.{alone}, tide.options(false));
        defer outcome.deinit();
        try testing.expectEqual(Why.plan, outcome.refused.why);
    }

    // …but after the first, each is: `intake` exists because step 0 made it.
    for ([_][]const u8{ reorder_intake, rename_again }) |second| {
        var outcome = try run(gpa, tide.source, &.{ rename_close, second }, tide.options(false));
        defer outcome.deinit();
        try testing.expect(outcome == .done);
        try testing.expectEqualStrings(proposed_rev, &outcome.done.before);
    }
    var twice = try run(gpa, tide.source, &.{ rename_close, rename_again }, tide.options(false));
    defer twice.deinit();
    try testing.expect(std.mem.indexOf(
        u8,
        twice.done.text,
        "(section :name door :at 16b :until (start chorus))",
    ) != null);
    try testing.expect(std.mem.indexOf(u8, twice.done.text, "intake") == null);
}

test "transaction: a refused later step leaves the document exactly as it was" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();

    // Step 1 resolves to nothing: there is no lane called `nope`. The
    // rename in step 0 went through in memory and is nowhere in the answer.
    var outcome = try transact(&tide, &.{ rename_close, resolves_nothing });
    defer outcome.deinit();
    try testing.expect(outcome == .refused);
    const refused = &outcome.refused;
    try testing.expectEqual(@as(usize, 1), refused.step);
    try testing.expectEqual(Why.plan, refused.why);
    try testing.expectEqual(@as(usize, 1), refused.diags.count(.edit_range_empty));
    try testing.expectEqual(@as(usize, 1), refused.diags.items().len);

    // The caller's text is its own document still: byte for byte the
    // proposal, with the revision the acceptance pins.
    try testing.expectEqualStrings(proposed_rev, &revision(tide.source));
    try testing.expect(std.mem.indexOf(u8, tide.source, "(start intake)") == null);
    var again = try support.Fixture.init(gpa, tide.source);
    defer again.deinit();

    // An ask that is not an operation stops its step the same way, with
    // the ask's own complaint.
    var nonsense = try run(gpa, tide.source, &.{ rename_close, "not json" }, tide.options(false));
    defer nonsense.deinit();
    try testing.expectEqual(Why.not_an_op, nonsense.refused.why);
    try testing.expectEqual(@as(usize, 1), nonsense.refused.step);
    try testing.expect(nonsense.refused.diags.count(.sjon_diagnostic) > 0);
}

test "transaction: a document a step produces that does not OPEN stops the whole thing" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();
    // The text step 0 produces: the rename's document.
    const renamed = try tide.byHand(gpa, tide_ops[0..1]);
    defer gpa.free(renamed);

    var scripted: support.Scripted = .{
        .opener = &tide.opener,
        .fault = .{
            .of = renamed,
            .code = .lane_duplicate,
            .severity = .err,
            .message = "scripted",
        },
    };
    const options: Options = .{ .loader = scripted.loader(), .opened = &tide.fx.loaded };
    var outcome = try run(gpa, tide.source, &tide_ops, options);
    defer outcome.deinit();
    try testing.expect(outcome == .refused);
    // Step 0, although step 0's own plan and splice went through: the
    // document it left behind is what did not open, and its report is the
    // answer's.
    try testing.expectEqual(@as(usize, 0), outcome.refused.step);
    try testing.expectEqual(Why.did_not_open, outcome.refused.why);
    try testing.expectEqual(@as(usize, 1), outcome.refused.diags.count(.lane_duplicate));
    try testing.expectEqualStrings("scripted", outcome.refused.diags.items()[0].message);

    // A WARNING in a reopened document is not an error: it stops nothing.
    // (The plans' own notes are what a host reports, not a load's.)
    scripted.fault.?.severity = .warning;
    var warned = try run(gpa, tide.source, &tide_ops, options);
    defer warned.deinit();
    try testing.expect(warned == .done);
    try testing.expectEqual(revision(warned.done.text), warned.done.after);
}

test "transaction: expect — the revision the caller was told, or plan_stale before anything is read" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();
    const here = revision(tide.source);

    // Matching: the transaction goes through.
    var matching = try run(gpa, tide.source, &tide_ops, .{
        .loader = tide.opener.loader(),
        .opened = &tide.fx.loaded,
        .expect = here,
    });
    defer matching.deinit();
    try testing.expect(matching == .done);

    // Not matching: one plan_stale naming both revisions, at step 0 — and
    // the ask is never read (this one is not an operation), the document
    // never loaded (the loader counts).
    const moved = try tide.byHand(gpa, tide_ops[0..1]);
    defer gpa.free(moved);
    var scripted: support.Scripted = .{ .opener = &tide.opener };
    var stale = try run(gpa, tide.source, &.{ "not json" }, .{
        .loader = scripted.loader(),
        .expect = revision(moved),
    });
    defer stale.deinit();
    try testing.expectEqual(Why.stale, stale.refused.why);
    try testing.expectEqual(@as(usize, 0), stale.refused.step);
    try testing.expectEqual(@as(usize, 1), stale.refused.diags.count(.plan_stale));
    const said = stale.refused.diags.items()[0];
    try testing.expect(std.mem.indexOf(u8, said.message, &revision(moved)) != null);
    try testing.expect(std.mem.indexOf(u8, said.message, &here) != null);
    try testing.expectEqual(@as(usize, 0), scripted.loads);
}

test "transaction: the CLI's gate refuses a step over a blocking document, and the wasm's plans it" {
    // `late_tempo` has no tempo point at tick 0 — `tempo_map_invalid` at
    // load — and inserting one is the edit that REPAIRS it.
    const gpa = testing.allocator;
    var fx = try support.Fixture.initUnchecked(gpa, support.late_tempo);
    defer fx.deinit();
    try testing.expectEqual(@as(usize, 1), fx.loaded.diags.count(.tempo_map_invalid));
    var opener = try support.Opener.init(gpa);
    defer opener.deinit();
    const repair = [_][]const u8{"{\"op\":\"insert-tempo\",\"at\":0,\"qpm\":120}"};

    // The CLI will not plan over the document as it stands: its own gate,
    // with the load's report, before the planner is asked anything.
    var gated = try run(gpa, fx.source, &repair, .{
        .loader = opener.loader(),
        .opened = &fx.loaded,
        .gate = .cli,
    });
    defer gated.deinit();
    try testing.expectEqual(Why.gated, gated.refused.why);
    try testing.expectEqual(@as(usize, 0), gated.refused.step);
    try testing.expectEqual(@as(usize, 1), gated.refused.diags.count(.tempo_map_invalid));

    // The wasm's: planned — and committed, because what came back opens.
    var planned = try run(gpa, fx.source, &repair, .{
        .loader = opener.loader(),
        .opened = &fx.loaded,
        .gate = .none,
    });
    defer planned.deinit();
    try testing.expect(planned == .done);
    const reopened = try opener.open(gpa, planned.done.text);
    defer support.Opener.release(gpa, reopened);
    try testing.expectEqual(@as(usize, 0), reopened.diags.count(.tempo_map_invalid));
    try testing.expectEqual(@as(usize, 2), reopened.doc.tempo.len);

    // …and with no gate an edit that leaves the document broken is still
    // stopped — by the reopen, with the report the gate would have shown.
    const transposes = [_][]const u8{
        "{\"op\":\"transpose\",\"sel\":{\"kinds\":[\"note\"]},\"semitones\":12}",
    };
    var still = try run(gpa, fx.source, &transposes, .{
        .loader = opener.loader(),
        .opened = &fx.loaded,
    });
    defer still.deinit();
    try testing.expectEqual(Why.did_not_open, still.refused.why);
    try testing.expectEqual(@as(usize, 1), still.refused.diags.count(.tempo_map_invalid));
}

test "undo: restores while the document is the one the transaction left, and answers null once it has moved" {
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();
    var outcome = try run(gpa, tide.source, &tide_ops, tide.options(false));
    defer outcome.deinit();
    try testing.expect(outcome == .done);
    const done = &outcome.done;

    var history = try done.history(gpa, tide.source);
    defer history.deinit();
    try testing.expect(history.intact());
    try testing.expectEqual(done.before, history.before);
    try testing.expectEqual(done.after, history.after);

    // At `after`: the document the transaction started from, byte for byte.
    var restored = (try undo(gpa, &history, done.text)).?;
    restored.deinit();

    // One further edit, and the same history no longer applies…
    const further = try oneStep(
        gpa,
        done.text,
        "{\"op\":\"retime\",\"sel\":{\"kinds\":[\"cue\"]," ++
            "\"range\":[369008640,369008641]},\"delta\":1}",
    );
    defer gpa.free(further);
    try testing.expect(!std.mem.eql(u8, &revision(further), &history.after));
    try testing.expect((try undo(gpa, &history, further)) == null);
    // …nor does the document the transaction started from.
    try testing.expect((try undo(gpa, &history, tide.source)) == null);

    // A history whose text is not the document `before` names — a record
    // truncated, or edited by hand — is not intact.
    var forged = try History.init(gpa, tide.source, done.after, done.after);
    defer forged.deinit();
    try testing.expect(!forged.intact());
}

test "History and undo: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // The house sweep (`host.zig`'s), over the two calls that allocate.
    const gpa = testing.allocator;
    var fx = try support.Fixture.init(gpa, support.native);
    defer fx.deinit();
    const here = revision(fx.source);
    var history = try History.init(gpa, fx.source, here, here);
    defer history.deinit();
    // No allocation on the way to "no": another document answers null.
    try testing.expect((try undo(gpa, &history, "another document")) == null);

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = History.init(failing.allocator(), fx.source, here, here);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
            continue;
        }
        var value = try result;
        value.deinit();
        break;
    }
    fail_index = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = undo(failing.allocator(), &history, fx.source);
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
            continue;
        }
        var value = (try result).?;
        value.deinit();
        break;
    }
}

test "transaction: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: the errdefer discipline behind "all or nothing": at EVERY
    // allocation index the call fails with error.OutOfMemory and
    // testing.allocator sees no leak; past the last index it succeeds. Two
    // transactions, so every exit is reached — one that commits two steps
    // and one whose second step is refused after the first was applied and
    // reopened — each over the caller's document and over a fresh load.
    const gpa = testing.allocator;
    var tide = try Tide.init(gpa);
    defer tide.deinit();

    const cases = [_]struct { ops: []const []const u8, refused: bool }{
        .{ .ops = &tide_ops, .refused = false },
        .{ .ops = &.{ rename_close, resolves_nothing }, .refused = true },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |fresh| {
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
                const result = run(failing.allocator(), tide.source, case.ops, tide.options(fresh));
                if (failing.has_induced_failure) {
                    try testing.expectError(error.OutOfMemory, result);
                } else {
                    var value = try result;
                    defer value.deinit();
                    try testing.expectEqual(case.refused, value == .refused);
                    break;
                }
            }
        }
    }
}

const any_rev = "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3";

test "readAsk: an array of operations, and the object beside its revision" {
    const gpa = testing.allocator;
    // A bare array: each operation's own bytes, verbatim; no revision.
    var bare = (try readAsk(gpa, " [ {\"op\":\"rename\"} , 7 ] ")).ask;
    defer bare.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), bare.ops.len);
    try testing.expectEqualStrings("{\"op\":\"rename\"}", bare.ops[0]);
    try testing.expectEqualStrings("7", bare.ops[1]);
    try testing.expectEqual(@as(?[64]u8, null), bare.expect);

    // The object: either member first; the revision read, lowercased.
    const upper = "355A24949144CB0E1E82B7A24B2DBBDB34DD9A266ACBA81C1EC36075025C10C3";
    for ([_][]const u8{
        "{\"ops\": [ {\"op\":\"a\"} ], \"revision\": \"" ++ any_rev ++ "\"}",
        "{\"revision\": \"" ++ upper ++ "\", \"ops\": [{\"op\":\"a\"}]}",
        "{\"ops\": [ {\"op\":\"a\"} ]}",
    }) |payload| {
        var ask = (try readAsk(gpa, payload)).ask;
        defer ask.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), ask.ops.len);
        try testing.expectEqualStrings("{\"op\":\"a\"}", ask.ops[0]);
        const expect = ask.expect orelse {
            try testing.expect(std.mem.endsWith(u8, payload, "} ]}"));
            continue;
        };
        try testing.expectEqualStrings(any_rev, &expect);
    }
}

test "readAsk: what is not a transaction's payload is said before anything is loaded" {
    const gpa = testing.allocator;
    // Two well-formed members, for the payloads that repeat one of them.
    const one_op = "\"ops\":[1]";
    const one_rev = "\"revision\":\"" ++ any_rev ++ "\"";
    const bad = [_]struct { payload: []const u8, said: []const u8 }{
        .{ .payload = "", .said = "empty" },
        .{ .payload = "  ", .said = "empty" },
        .{ .payload = "{\"op\":\"rename\"}", .said = "other than" }, // one operation
        .{ .payload = "17", .said = "neither" },
        .{ .payload = "[]", .said = "empty array" },
        .{ .payload = "{\"ops\":[]}", .said = "empty array" },
        .{ .payload = "[{\"op\":\"a\"}", .said = "not closed" },
        .{ .payload = "[{\"op\":\"a\"}] x", .said = "after its array" },
        .{ .payload = "[1 2]", .said = "followed by" },
        .{ .payload = "[,]", .said = "JSON value" },
        .{ .payload = "{}", .said = "no \"ops\"" },
        .{ .payload = "{\"ops\":{}}", .said = "array of operations" },
        .{ .payload = "{\"ops\":[1],\"revision\":64}", .said = "64 hex" },
        .{ .payload = "{\"ops\":[1],\"revision\":\"355a\"}", .said = "64 hex" },
        .{ .payload = "{\"ops\":[1],\"expect\":\"" ++ any_rev ++ "\"}", .said = "other than" },
        .{ .payload = "{\"ops\":[1],\"ops\":[2]}", .said = "twice" },
        .{ .payload = "{" ++ one_op ++ "," ++ one_rev ++ "," ++ one_rev ++ "}", .said = "twice" },
        .{ .payload = "{\"ops\":[1]", .said = "not closed" },
        .{ .payload = "{\"ops\":[1]} 1", .said = "after its object" },
        .{ .payload = "{\"ops\":[1] \"revision\":\"" ++ any_rev ++ "\"}", .said = "do not read" },
    };
    for (bad) |case| {
        const read = try readAsk(gpa, case.payload);
        if (read != .bad) {
            std.debug.print("read as an ask: {s}\n", .{case.payload});
            return error.TestUnexpectedResult;
        }
        if (std.mem.indexOf(u8, read.bad, case.said) == null) {
            std.debug.print("said otherwise: {s} → {s}\n", .{ case.payload, read.bad });
            return error.TestUnexpectedResult;
        }
    }
}

test "readAsk: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    const gpa = testing.allocator;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = readAsk(failing.allocator(), "[{\"op\":\"a\"},{\"op\":\"b\"}]");
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
            continue;
        }
        var ask = (try result).ask;
        try testing.expectEqual(@as(usize, 2), ask.ops.len);
        ask.deinit(gpa);
        break;
    }
}
