//! `tempura edit DOC --op '<json>' [--dry-run] [--select …]` — plan and
//! apply one operation; `--ops '<json array>'` — several as ONE
//! transaction; `--undo RECORD` — one revision-checked step back.
//!
//! Plan 10's row, over plan 07's contract: "plans and applies one
//! operation (07); `--dry-run` prints the actions; `--select` takes the
//! selection spelling".
//!
//! ## One operation, two artifacts
//!
//! The verb runs the same two steps either way — `edit.plan` then
//! `edit.apply` — and `--dry-run` stops after the first and prints what
//! it produced. The actions are the plan's own text (`Plan.text`), which
//! is exactly what the corpus pins for an `edit-*` case: a rehearsal a
//! person reads and a golden a machine diffs are the same bytes, so
//! there is no second rendering to drift.
//!
//! ## `--select` is a `"sel"`, and nothing new
//!
//! Plan 10 gives `--select` "the selection spelling". The spelling
//! already exists: `"sel"` inside `--op`'s JSON, documented in
//! `edit/edit.zig`'s header (`{"lanes": […], "range": [from, to),
//! "kinds": […], "keys": […]}`). So `--select` takes that object and is
//! MERGED into the operation — a second vocabulary for one question would
//! be a second thing to get wrong. Given both, `--select` wins, because a
//! flag on the command line is the later word.
//!
//! ## Which load errors stop an edit
//!
//! All of them but two, and `edit.blocksEdit` (`edit/host.zig`, where
//! the rule is spelled once) says which two and why: an anchor's FILE
//! being unreadable or not matching its `:size` / `:sha256` is not about
//! anything an edit acts on, because a bound operation walks the inline
//! dump's own forms in the tree. Such a diagnostic is still PRINTED — it
//! is an error and the user hears it — and the edit goes through, so the
//! exit code is 0 with an error line on stderr. That combination is
//! deliberate: the verb's product is the document's text, the document's
//! text was produced correctly, and the thing that is wrong is a file
//! this invocation never needed.
//!
//! ## A refusal is an answer
//!
//! Plan 07: "an operation that cannot be done yields an empty action list
//! and a diagnostic with the span of the node it refused on". So a
//! refusal prints its diagnostic, writes NO document, and exits 1 — the
//! document code, because the refusal is a fact about this document and
//! this ask. An operation that is not an operation at all (bad JSON, an
//! unknown head) is the INVOCATION's fault and exits 2.
//!
//! ## A transaction is all or nothing
//!
//! `--ops` is `edit.run` (`edit/transaction.zig`): each operation planned
//! over the document the one before it PRODUCED and reopened through this
//! verb's own load, and the document written only if every step's opens
//! clean. A step that cannot go through stops the whole transaction: its
//! own diagnostics go to stderr — the step is named when the document is
//! what did not open — the exit is 1, and no document is written. An
//! `--ops` that is not a JSON array of operations is the invocation's
//! fault and exits 2, before the document is loaded. `--select` and
//! `--dry-run` are the one operation's: a transaction has no selection to
//! merge and no rehearsal of its own.
//!
//! ## The revision, and the record
//!
//! A document's revision is the SHA-256 of its bytes (`edit.revision`).
//! `--expect REV` refuses, with `plan_stale`, an edit asked of a document
//! at any other revision — a plan shown to an author, committed after the
//! document moved, lands on whatever its addresses now name. `--record
//! PATH` writes what a committed edit remembers: the two revisions, the
//! operations as given, and the document as it was. `--undo RECORD` puts
//! that document back through `edit.undo`, only while the document is
//! still the one the edit left — the check and the restore are ONE call in
//! the engine, so there is no second implementation here to drift. A
//! record whose text does not hash to its revision is refused as corrupt.

const std = @import("std");
const tempura = @import("tempura");

const Cli = @import("Cli.zig");
const Diags = @import("Diags.zig");

const edit = tempura.edit;
const Diag = tempura.Diag;

/// What a committed edit leaves the verb to emit: the document, the
/// operations as they were given (what a record carries), and the report
/// a successful edit still owes stderr.
const Committed = struct {
    /// The invocation's arena owns it.
    text: []const u8,
    /// A JSON array of operations.
    ops: []const u8,
    /// The plan's or the transaction's warnings; the verb's to free.
    notes: Diag.List,
};

/// What planning an edit came to: a document to emit, or the verb's whole
/// answer — a refusal, a rehearsal, or a usage error, already said.
const Answer = union(enum) { committed: Committed, exit: u8 };

/// The verb: load the document, apply the edit the flags spell, and emit
/// the edited document — or, under `--dry-run`, the actions; or, under
/// `--undo`, the document a record remembers. `Exit.usage` for an ask
/// that is not an operation, `Exit.errors` for a refused plan or a
/// blocking load error, and every value it builds is freed before it
/// returns.
pub fn run(ctx: *const Cli.Ctx) Cli.Error!u8 {
    if (ctx.cmd.edit.undo) |record| return undoRun(ctx, record);

    var loaded = switch (try ctx.loadDoc()) {
        .failed => |code| return code,
        .ok => |l| l,
    };
    defer loaded.deinit();

    // An edit over a document that does not hold together would plan
    // against addresses the document layer has already complained
    // about — so a load error stops the verb, with two exceptions named
    // in `edit.blocksEdit`. The report goes out either way: a tolerated
    // error is still an error and the user hears it.
    const blocking = edit.anyBlocksEdit(loaded.result.diags.items());
    try ctx.report(loaded.space(), loaded.result.diags.items());
    if (blocking) return Cli.Exit.errors;

    // `--expect`: the revision the caller was told the document is at.
    if (ctx.cmd.edit.expect) |want| {
        const found = edit.revision.revision(loaded.source);
        if (!std.mem.eql(u8, &want, &found)) return staleEdit(ctx, &loaded, want, found);
    }

    const committed = switch (try commit(ctx, &loaded)) {
        .committed => |c| c,
        .exit => |code| return code,
    };
    var notes = committed.notes;
    defer notes.deinit();

    // The record before the document. A record of an edit that was not
    // written is harmless — the document is not at its `after`, so the
    // undo is `plan_stale` — while a written document without its record
    // is a transaction that cannot be taken back.
    if (ctx.cmd.edit.record) |path| {
        const record = try recordJson(ctx, &loaded, &committed);
        if (!try ctx.writeFile(path, record)) return Cli.Exit.usage;
    }

    if (!try ctx.emit(committed.text)) return Cli.Exit.usage;
    // Warnings survive a successful edit and are worth saying: an
    // `edit_inexact` is a document that is not quite what was asked for.
    try ctx.report(loaded.space(), notes.items());
    return Cli.Exit.ok;
}

/// The edit the flags spell: `--ops`, a transaction, or the one `--op`.
fn commit(ctx: *const Cli.Ctx, loaded: *Cli.Loaded) Cli.Error!Answer {
    if (ctx.cmd.edit.ops) |text| return transact(ctx, loaded, text);
    return applyOne(ctx, loaded);
}

/// One `--op`: planned over the document, applied, and the document
/// handed back — or, under `--dry-run`, the plan printed and the verb
/// answered.
fn applyOne(ctx: *const Cli.Ctx, loaded: *Cli.Loaded) Cli.Error!Answer {
    const op_json = switch (try merged(ctx)) {
        .ok => |text| text,
        .failed => |code| return .{ .exit = code },
    };

    // The map is the one `fromSource` already derived; handing it in is
    // what keeps the document's time from being derived twice.
    var planned = try edit.planJson(
        ctx.gpa,
        &loaded.result.doc,
        loaded.source,
        &loaded.result.map,
        op_json,
    );
    defer planned.deinit();
    const plan = switch (planned) {
        .plan => |*p| p,
        .not_an_op => |*reasons| {
            // The spans index the OPERATION's text, not the document's.
            try Diags.render(ctx.err, "<--op>", .bytes, reasons.items(), ctx.style);
            return .{ .exit = Cli.Exit.usage };
        },
    };

    if (!plan.committable()) {
        try ctx.report(loaded.space(), plan.diags.items());
        return .{ .exit = Cli.Exit.errors };
    }

    if (ctx.cmd.edit.dry_run) {
        const actions = try plan.text(ctx.arena);
        if (!try ctx.emit(actions)) return .{ .exit = Cli.Exit.usage };
        return .{ .exit = Cli.Exit.ok };
    }

    var applied = try edit.apply(ctx.gpa, loaded.source, plan);
    defer applied.deinit();
    if (applied.diags.hasErrors()) {
        try ctx.report(loaded.space(), applied.diags.items());
        return .{ .exit = Cli.Exit.errors };
    }
    return .{ .committed = .{
        .text = try ctx.arena.dupe(u8, applied.text),
        .ops = try std.fmt.allocPrint(ctx.arena, "[{s}]", .{op_json}),
        .notes = try copied(ctx.gpa, plan.diags.items()),
    } };
}

/// `--ops`: one transaction, every operation or none (`edit.run`).
fn transact(ctx: *const Cli.Ctx, loaded: *Cli.Loaded, ops_text: []const u8) Cli.Error!Answer {
    var ask = switch (edit.transaction.readAsk(ctx.gpa, ops_text) catch return error.OutOfMemory) {
        .ask => |read| read,
        .bad => |why| {
            try ctx.err.print("tempura: --ops is not a transaction: {s}\n", .{why});
            return .{ .exit = Cli.Exit.usage };
        },
    };
    defer ask.deinit(ctx.gpa);

    // The reopen goes through this verb's own load (`Ctx.loadDocFrom`'s:
    // the schema and a store rooted at the document's directory), and the
    // gate is the CLI's — already asked of the document in hand, so it
    // can only ever matter for a document a step produced.
    const through: DocLoader = .{ .io = ctx.io, .dir = ctx.inputDir() };
    var outcome = try edit.run(ctx.gpa, loaded.source, ask.ops, .{
        .loader = .{ .ctx = &through, .load = DocLoader.load },
        .opened = &loaded.result,
        .expect = ctx.cmd.edit.expect,
        .gate = .cli,
    });
    defer outcome.deinit();
    switch (outcome) {
        .refused => |*r| {
            try sayRefusal(ctx, loaded, ask.ops.len, r);
            return .{ .exit = Cli.Exit.errors };
        },
        .done => |*d| {
            // The notes move out of the answer; the rest of it is freed
            // with the outcome.
            const notes = d.notes;
            d.notes = .init(ctx.gpa);
            return .{ .committed = .{
                .text = try ctx.arena.dupe(u8, d.text),
                .ops = try opsJson(ctx.arena, ask.ops),
                .notes = notes,
            } };
        },
    }
}

/// The transaction's loader in this verb: `Ctx.loadDocFrom`'s own load —
/// the schema and a store rooted at the document's directory — answering
/// the bare `doc.Result` the engine frees.
const DocLoader = struct {
    io: std.Io,
    dir: []const u8,

    fn load(
        ctx: *const anyopaque,
        load_gpa: std.mem.Allocator,
        source: [:0]const u8,
    ) error{OutOfMemory}!*tempura.doc.Result {
        const self: *const DocLoader = @ptrCast(@alignCast(ctx));
        const result = try load_gpa.create(tempura.doc.Result);
        errdefer load_gpa.destroy(result);
        var schema = try tempura.Schema.load(load_gpa);
        defer schema.deinit();
        var store = tempura.FsStore.init(load_gpa, self.io, self.dir);
        defer store.deinit();
        result.* = try tempura.doc.fromSource(load_gpa, &schema, source, store.resolver());
        return result;
    }
};

/// The operations as a JSON array again — each one's own bytes as it was
/// given, which is what a record carries.
fn opsJson(arena: std.mem.Allocator, ops: []const []const u8) Cli.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeByte('[');
    for (ops, 0..) |op, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll(op);
    }
    try w.writeByte(']');
    return out.written();
}

/// A report copied into a list of the verb's own, to outlive the plan or
/// the document it was read off.
fn copied(gpa: std.mem.Allocator, report: []const Diag.Diagnostic) Cli.Error!Diag.List {
    var notes: Diag.List = .init(gpa);
    errdefer notes.deinit();
    try notes.extend(report);
    return notes;
}

/// A refused transaction on stderr: the step, when the document is what
/// did not open — or when the step is not the first, whose text nobody is
/// looking at — then the diagnostics that stopped it, each in the space
/// its spans index.
fn sayRefusal(
    ctx: *const Cli.Ctx,
    loaded: *const Cli.Loaded,
    of: usize,
    r: *const edit.transaction.Refused,
) Cli.Error!void {
    if (r.why == .did_not_open or r.step > 0) {
        try ctx.err.print("tempura: --ops: step {d} of {d} {s}; no document was written\n", .{
            r.step + 1, of, r.why.says(),
        });
    }
    // Over the document in hand: its plan's refusal, the gate's, the
    // splice's, and a revision that does not match are all said where the
    // user is looking. An ask that is not an operation spans the ask.
    const over_document = r.why != .not_an_op and
        (r.why == .stale or (r.step == 0 and r.why != .did_not_open));
    if (over_document) return ctx.report(loaded.space(), r.diags.items());
    var label: std.Io.Writer.Allocating = .init(ctx.arena);
    if (r.why == .not_an_op) {
        try label.writer.print("<--ops[{d}]>", .{r.step});
    } else if (r.why == .did_not_open) {
        try label.writer.print("<the document step {d} produced>", .{r.step + 1});
    } else try label.writer.print("<the document step {d} planned over>", .{r.step + 1});
    try Diags.render(ctx.err, label.written(), .bytes, r.diags.items(), ctx.style);
}

/// `--expect` against another document: one `plan_stale` naming both
/// revisions, the document's code, and no document.
fn staleEdit(
    ctx: *const Cli.Ctx,
    loaded: *const Cli.Loaded,
    made_against: [64]u8,
    found: [64]u8,
) Cli.Error!u8 {
    var report: Diag.List = .init(ctx.gpa);
    defer report.deinit();
    try edit.revision.sayStale(&report, "this edit", made_against, found);
    try ctx.report(loaded.space(), report.items());
    return Cli.Exit.errors;
}

/// The record `--record` writes, on one line:
/// `{"before":"<rev>","after":"<rev>","ops":[…as given…],"text":"<the
/// document as it was>"}` — what `--undo` reads back into a `History`.
/// The invocation's arena owns it.
fn recordJson(
    ctx: *const Cli.Ctx,
    loaded: *const Cli.Loaded,
    committed: *const Committed,
) Cli.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const w = &out.writer;
    try w.writeAll("{\"before\":\"");
    try w.writeAll(&edit.revision.revision(loaded.source));
    try w.writeAll("\",\"after\":\"");
    try w.writeAll(&edit.revision.revision(committed.text));
    try w.writeAll("\",\"ops\":");
    try w.writeAll(committed.ops);
    try w.writeAll(",\"text\":");
    try writeJson(w, @as([]const u8, loaded.source));
    try w.writeAll("}\n");
    return out.written();
}

/// `--undo RECORD`: put back the document a committed edit started from,
/// only while the document is still the one that edit left.
///
/// The document is read for its bytes and no more — the question is what
/// revision it is at, and the engine asks it. A record that cannot be
/// read, is not a record, or whose text is not the document its `before`
/// names is the invocation's fault and exits 2.
fn undoRun(ctx: *const Cli.Ctx, record_path: []const u8) Cli.Error!u8 {
    const source = Cli.load(ctx.arena, ctx.io, ctx.cmd.path) catch |e|
        return Cli.reportLoadFailure(ctx, e);
    const bytes = Cli.load(ctx.arena, ctx.io, record_path) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        try ctx.err.print("tempura: {s}: could not read\n", .{Diags.label(record_path)});
        return Cli.Exit.usage;
    };
    var history = (try readRecord(ctx, record_path, bytes)) orelse return Cli.Exit.usage;
    defer history.deinit();
    var index = try Diags.LineIndex.build(ctx.arena, source);

    // The check and the restore are one call: no moment between asking
    // whether the document is current and putting the text back.
    var restored = (try edit.undo(ctx.gpa, &history, source)) orelse {
        var report: Diag.List = .init(ctx.gpa);
        defer report.deinit();
        try edit.revision.sayStale(
            &report,
            "this undo",
            history.after,
            edit.revision.revision(source),
        );
        try ctx.report(.{ .text = &index }, report.items());
        return Cli.Exit.errors;
    };
    defer restored.deinit();

    if (!try ctx.emit(restored.text)) return Cli.Exit.usage;
    return Cli.Exit.ok;
}

/// A record as `--record` wrote it. Null having said what is wrong with
/// it: a file that is not a record, or one whose text is not the document
/// its `before` names, is corrupt and is not restored.
fn readRecord(
    ctx: *const Cli.Ctx,
    path: []const u8,
    bytes: []const u8,
) Cli.Error!?tempura.edit.History {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa, bytes, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return corruptRecord(ctx, path, "it is not JSON"),
    };
    defer parsed.deinit();
    const members = switch (parsed.value) {
        .object => |o| o,
        else => return corruptRecord(ctx, path, "it is not a JSON object"),
    };
    const before = memberString(members, "before") orelse
        return corruptRecord(ctx, path, "it carries no \"before\" revision");
    const after = memberString(members, "after") orelse
        return corruptRecord(ctx, path, "it carries no \"after\" revision");
    const text = memberString(members, "text") orelse
        return corruptRecord(ctx, path, "it carries no \"text\"");
    const made = edit.revision.parseRevision(before) orelse
        return corruptRecord(ctx, path, "its \"before\" is not a revision");
    const left = edit.revision.parseRevision(after) orelse
        return corruptRecord(ctx, path, "its \"after\" is not a revision");

    var history = try tempura.edit.History.init(ctx.gpa, text, made, left);
    if (history.intact()) return history;
    history.deinit();
    return corruptRecord(ctx, path, "its text does not hash to its \"before\" revision");
}

/// The one way the verb says a record is not one: a usage error's exit.
fn corruptRecord(
    ctx: *const Cli.Ctx,
    path: []const u8,
    why: []const u8,
) Cli.Error!?tempura.edit.History {
    try ctx.err.print("tempura: {s}: not a transaction record: {s}\n", .{ Diags.label(path), why });
    return null;
}

/// A record's `key`, when it is a string.
fn memberString(members: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (members.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

const Merged = union(enum) { ok: []const u8, failed: u8 };

/// `--op`, with `--select`'s object under its `"sel"` key.
///
/// Both are JSON, so the merge is JSON's: parse, set, print. Neither is
/// interpreted here — `Op.fromJson` is the one reader of this grammar and
/// every complaint about it should come from there, with its wording.
fn merged(ctx: *const Cli.Ctx) Cli.Error!Merged {
    const op_text = ctx.cmd.edit.op.?;
    const sel_text = ctx.cmd.edit.select orelse return .{ .ok = op_text };

    var op = std.json.parseFromSlice(std.json.Value, ctx.gpa, op_text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("tempura: --op is not JSON ({s})\n", .{@errorName(e)});
            return .{ .failed = Cli.Exit.usage };
        },
    };
    defer op.deinit();
    var sel = std.json.parseFromSlice(std.json.Value, ctx.gpa, sel_text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("tempura: --select is not JSON ({s})\n", .{@errorName(e)});
            return .{ .failed = Cli.Exit.usage };
        },
    };
    defer sel.deinit();

    if (op.value != .object) {
        try ctx.err.writeAll("tempura: --op takes one JSON object\n");
        return .{ .failed = Cli.Exit.usage };
    }
    if (sel.value != .object) {
        try ctx.err.writeAll(
            "tempura: --select takes one JSON object of lanes, range, kinds and keys\n",
        );
        return .{ .failed = Cli.Exit.usage };
    }

    // WRITTEN, never mutated. `parseFromSlice`'s `ObjectMap` holds its
    // storage in the `Parsed`'s own arena, and `put`ting into it with any
    // other allocator frees the old index header with the wrong one the
    // moment the map outgrows its capacity — a heap corruption this verb
    // shipped for an afternoon, reachable from an `--op` with fifteen
    // keys and a `--select` beside it. So the merge emits TEXT: each of
    // the operation's own pairs, then `"sel"`, into the invocation's
    // arena, with nothing written back into either parse.
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const w = &out.writer;
    try w.writeByte('{');
    var it = op.value.object.iterator();
    while (it.next()) |entry| {
        // The flag is the later word, so the operation's own `"sel"` is
        // dropped rather than emitted twice.
        if (std.mem.eql(u8, entry.key_ptr.*, "sel")) continue;
        try writeJson(w, entry.key_ptr.*);
        try w.writeByte(':');
        try writeJson(w, entry.value_ptr.*);
        try w.writeByte(',');
    }
    try w.writeAll("\"sel\":");
    try writeJson(w, sel.value);
    try w.writeByte('}');
    return .{ .ok = out.written() };
}

/// One JSON value onto `w`. `Stringify.value` fails only the way the
/// writer does, and this one is allocating, so the only failure is
/// exhaustion.
fn writeJson(w: *std.Io.Writer, v: anytype) Cli.Error!void {
    std.json.Stringify.value(v, .{}, w) catch |e| switch (e) {
        error.WriteFailed => return error.WriteFailed,
    };
}

const t = std.testing;
// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// A scratch copy of the edit engine's own native fixture, as a file the
/// CLI can be pointed at.
const Doc = struct {
    tmp: std.testing.TmpDir,
    path: [:0]u8,

    const source =
        \\; impulsos — the native fixture
        \\(timeline :title "impulsos" :length 8bar :end loop)
        \\
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(section :name intro :at 0bar :dur 4bar)
        \\(cue :name "the drop" :at 4bar)
        \\
        \\(lane :name flash :target flash
        \\  ; the downbeat
        \\  (note :at 0q :dur 0.5q :key 36 :vel 110)
        \\  (note :at 1q :dur 0.5q :key 60 :vel 90)
        \\  (note :at 2q :dur 0.5q :key 36 :vel 80))
        \\(lane :name glow :kind curve :target glow
        \\  (keyframe :at 0q :value 0.2 :ease hold)
        \\  (keyframe :at 4q :value 0.9 :ease in-cubic))
        \\
    ;

    fn init() !Doc {
        return of(source);
    }

    /// A scratch copy of `text`, as a file the CLI can be pointed at.
    fn of(text: []const u8) !Doc {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "doc.sjon", .data = text });
        var d: Doc = .{ .tmp = tmp, .path = undefined };
        d.path = try d.scratch("doc.sjon");
        return d;
    }

    /// A path beside the document, in its own scratch directory.
    fn scratch(self: *const Doc, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(
            t.allocator,
            ".zig-cache/tmp/{s}/{s}",
            .{ self.tmp.sub_path, name },
            0,
        );
    }

    fn deinit(self: *Doc) void {
        t.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

/// A repo file's bytes, NUL-terminated. The caller frees.
fn repoBytes(gpa: std.mem.Allocator, rel: []const u8) ![:0]u8 {
    const path = try Cli.repoPath(gpa, rel);
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAllocOptions(
        std.testing.io,
        path,
        gpa,
        .limited(8 << 20),
        .of(u8),
        0,
    );
}

/// A scratch file's bytes. The caller frees.
fn scratchBytes(d: *const Doc, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    return d.tmp.dir.readFileAlloc(std.testing.io, name, gpa, .limited(8 << 20));
}

const tide_rename = "{\"op\":\"rename\",\"what\":\"section\",\"from\":\"close\",\"to\":\"intake\"}";
const tide_reorder =
    "{\"op\":\"reorder\",\"what\":\"section\",\"name\":\"intake\",\"after\":\"chorus\"}";
/// The Tide acceptance's transaction: `close` renamed to `intake`, then
/// `intake` moved to stand after `chorus` — which exists only once the
/// first operation has made it.
const tide_ops = "[" ++ tide_rename ++ "," ++ tide_reorder ++ "]";
/// The same, with a second step that resolves to nothing.
const tide_ops_refused = "[" ++ tide_rename ++ "," ++
    "{\"op\":\"retime\",\"sel\":{\"lanes\":[\"nope\"]},\"delta\":1}]";
/// The proposal's revision: `shasum -a 256 docs/plans/tide/proposed.sjon`.
const proposed_rev = "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3";
/// One further edit, which moves the document past a record: the first
/// cue one tick later.
const nudge = "{\"op\":\"retime\",\"sel\":{\"kinds\":[\"cue\"],\"range\":[369008640,369008641]}," ++
    "\"delta\":1}";

test "edit --dry-run: the actions are printed and the document is not touched" {
    const a = t.allocator;
    var d = try Doc.init();
    defer d.deinit();

    var c = try Cli.invoke(&.{
        "tempura",
        "edit",
        d.path,
        "--dry-run",
        "--op",
        "{\"op\":\"transpose\",\"sel\":{\"lanes\":[\"flash\"]},\"semitones\":12}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    try t.expectEqualStrings("", c.err.written());

    // Plan 07's action grammar, one action per line, as the corpus pins
    // it — three notes, three `set_keyword :key`s.
    try t.expect(std.mem.startsWith(u8, c.out.written(), "[\n{\"op\":\"set_keyword\""));
    try t.expect(std.mem.indexOf(u8, c.out.written(), "\"key\":\"key\",\"value\":48") != null);

    const after = try d.tmp.dir.readFileAlloc(std.testing.io, "doc.sjon", a, .limited(1 << 20));
    defer a.free(after);
    try t.expectEqualStrings(Doc.source, after);
}

test "edit: the applied document keeps every byte the edit did not touch" {
    var d = try Doc.init();
    defer d.deinit();

    var c = try Cli.invoke(&.{
        "tempura",
        "edit",
        d.path,
        "--op",
        "{\"op\":\"velocity\",\"sel\":{\"lanes\":[\"flash\"],\"keys\":[36]},\"vel\":64}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);

    const text = c.out.written();
    try t.expect(
        std.mem.indexOf(
            u8,
            text,
            "  ; the downbeat\n  (note :at 0q :dur 0.5q :key 36 :vel 64)",
        ) != null,
    );
    // The key that was not selected is untouched.
    try t.expect(std.mem.indexOf(u8, text, "(note :at 1q :dur 0.5q :key 60 :vel 90)") != null);
    // …and so is the header comment.
    try t.expect(std.mem.startsWith(u8, text, "; impulsos — the native fixture\n"));
}

test "edit --select: the flag supplies the operation's selection" {
    var d = try Doc.init();
    defer d.deinit();

    // The operation carries no `"sel"` at all; the flag is the whole of
    // it.
    var c = try Cli.invoke(&.{
        "tempura",
        "edit",
        d.path,
        "--dry-run",
        "--op",
        "{\"op\":\"transpose\",\"semitones\":1}",
        "--select",
        "{\"lanes\":[\"flash\"],\"keys\":[60]}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    // One note carries key 60, so one action.
    try t.expect(std.mem.indexOf(u8, c.out.written(), "\"value\":61") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, c.out.written(), "set_keyword"));
}

test "edit: an operation that is not one is a usage error and writes nothing" {
    var d = try Doc.init();
    defer d.deinit();

    for ([_][:0]const u8{ "{", "{\"op\":\"rewind\"}", "[]" }) |bad| {
        var c = try Cli.invoke(&.{ "tempura", "edit", d.path, "--op", bad });
        defer c.deinit();
        try t.expectEqual(Cli.Exit.usage, c.code);
        try t.expectEqualStrings("", c.out.written());
        try t.expect(std.mem.indexOf(u8, c.err.written(), "sjon_diagnostic") != null);
    }
}

test "edit: a refusal writes no document and carries the engine's diagnostic" {
    var d = try Doc.init();
    defer d.deinit();

    // A meter point off a bar line is plan 07's `edit_off_bar`.
    var c = try Cli.invoke(&.{
        "tempura", "edit",                                                    d.path,
        "--op",    "{\"op\":\"insert-meter\",\"at\":46126080,\"sig\":[3,4]}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.errors, c.code);
    try t.expectEqualStrings("", c.out.written());
    try t.expect(std.mem.indexOf(u8, c.err.written(), "edit_off_bar") != null);
}

test "edit --select: a large --op object merges without freeing anybody else's memory" {
    // The bug: `--select` used to `put` into the `ObjectMap`
    // `parseFromSlice` returned, with the CLI's allocator rather than the
    // parse's arena. Under sixteen keys the map never grows and nothing
    // happens; past a capacity boundary the old index header is freed
    // with the wrong allocator and the process aborts (exit 134 under a
    // non-debug allocator, a detected invalid free under this one).
    //
    // Twenty keys, so the boundary is crossed whatever the growth policy,
    // and the merge is checked to have kept every one of them.
    const a = t.allocator;
    var d = try Doc.init();
    defer d.deinit();

    var op: std.Io.Writer.Allocating = .init(a);
    defer op.deinit();
    try op.writer.writeAll("{\"op\":\"transpose\",\"semitones\":12");
    for (0..20) |i| try op.writer.print(",\"k{d}\":{d}", .{ i, i });
    try op.writer.writeAll("}");
    const op_json = try a.dupeZ(u8, op.written());
    defer a.free(op_json);

    var c = try Cli.invoke(&.{
        "tempura", "edit",  d.path,     "--dry-run",
        "--op",    op_json, "--select", "{\"lanes\":[\"flash\"],\"kinds\":[\"note\"]}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    // The operation still transposes — the merge kept `"op"` and
    // `"semitones"` and did not truncate at the boundary.
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, c.out.written(), "set_keyword"));
    try t.expect(std.mem.indexOf(u8, c.out.written(), "\"value\":48") != null);
}

test "edit --select: the flag's selection replaces the operation's own" {
    var d = try Doc.init();
    defer d.deinit();

    // Both carry a `"sel"`; the flag is the later word, and the merged
    // object carries exactly one.
    var c = try Cli.invoke(&.{
        "tempura",
        "edit",
        d.path,
        "--dry-run",
        "--op",
        "{\"op\":\"transpose\",\"semitones\":1,\"sel\":{\"lanes\":[\"glow\"]}}",
        "--select",
        "{\"lanes\":[\"flash\"],\"keys\":[60]}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    // Key 60 is the one note the flag's selection covers; `glow` has no
    // notes at all, so the operation's own `"sel"` would have planned
    // nothing.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, c.out.written(), "set_keyword"));
    try t.expect(std.mem.indexOf(u8, c.out.written(), "\"value\":61") != null);
}

test "edit: an unresolved anchor does not block an edit whose tier is inline" {
    // The bug: the verb refused ANY load error, and every bound fixture
    // names a file that is not beside it (`anchor_unavailable`), so no
    // bound edit was reachable through the CLI at all. The diagnostic is
    // still printed — it is an error and the user hears it — and the
    // edit goes through.
    const a = t.allocator;
    const path = try Cli.repoPath(a, "corpus/edit-bound-it-shared/doc.sjon");
    defer a.free(path);

    var c = try Cli.invoke(&.{
        "tempura", "edit", path, "--dry-run",
        "--op",
        "{\"op\":\"velocity\",\"sel\":{\"lanes\":[\"lead\"]},\"vel\":64," ++
            "\"allow-shared\":true}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    try t.expect(std.mem.indexOf(u8, c.err.written(), "anchor_unavailable") != null);
    // 64 · 64/127 = 32, written into the volume column of the one cell.
    try t.expect(std.mem.indexOf(u8, c.out.written(), "\"key\":\"vol\",\"value\":32") != null);
}

test "edit: a document that does not PARSE is still refused" {
    // The narrowing is two codes wide and no wider: a parse error means
    // the addresses a plan names do not exist.
    const path = try Cli.repoPath(t.allocator, "src/cli/testdata/bad-doc.sjon");
    defer t.allocator.free(path);
    var c = try Cli.invoke(&.{
        "tempura", "edit",                          path, "--dry-run",
        "--op",    "{\"op\":\"merge\",\"sel\":{}}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.errors, c.code);
    try t.expectEqualStrings("", c.out.written());
    try t.expect(std.mem.indexOf(u8, c.err.written(), "lane_duplicate") != null);
}

test "edit: the two bound corpus cases run through the verb, not only the engine" {
    // `corpus/edit-bound-{smf-pair,it-cell}` carry their anchor's file
    // beside them (`zig build fixtures`), so they load clean and the
    // operation the corpus pins as a PLAN is applied here as TEXT — the
    // two halves of plan 07's contract over one document.
    const a = t.allocator;
    const cases = [_]struct { case: []const u8, op: [:0]const u8, want: []const u8 }{
        .{
            .case = "corpus/edit-bound-smf-pair/doc.sjon",
            .op = "{\"op\":\"retime\",\"sel\":{\"lanes\":[\"kick\"],\"kinds\":[\"note\"]," ++
                "\"range\":[0,1]},\"delta\":92252160}",
            // The pair moved a whole bar's half: the `note-on` is now at
            // SMF tick 960 and the `note-off` at 1200, after the events
            // it crossed.
            .want = "(note-on :at 960 :ch 1 :key 36 :vel 100)",
        },
        .{
            .case = "corpus/edit-bound-it-cell/doc.sjon",
            .op = "{\"op\":\"retime\",\"sel\":{\"lanes\":[\"lead\"],\"kinds\":[\"note\"]," ++
                "\"range\":[92252160,92252161]},\"delta\":5765760}",
            // Three of the twenty-four ticks a row holds at speed 24, so
            // the cell is delayed inside the row it already sits in.
            .want = "SD3",
        },
    };

    for (cases) |c| {
        const path = try Cli.repoPath(a, c.case);
        defer a.free(path);
        var got = try Cli.invoke(&.{ "tempura", "edit", path, "--op", c.op });
        defer got.deinit();
        try t.expectEqual(Cli.Exit.ok, got.code);
        try t.expectEqualStrings("", got.err.written());
        try t.expect(std.mem.indexOf(u8, got.out.written(), c.want) != null);
        // Layout preserved: the document's own header comment survives.
        try t.expect(
            std.mem.startsWith(u8, got.out.written(), "; A document whose one anchor is an INLINE"),
        );
    }
}

test "edit: -o writes the edited document, and the input is left alone" {
    const a = t.allocator;
    var d = try Doc.init();
    defer d.deinit();

    const dest = try std.fmt.allocPrintSentinel(
        a,
        ".zig-cache/tmp/{s}/edited.sjon",
        .{d.tmp.sub_path},
        0,
    );
    defer a.free(dest);

    var c = try Cli.invoke(&.{
        "tempura", "edit", d.path, "-o", dest,
        "--op",
        "{\"op\":\"remove\",\"sel\":{\"lanes\":[\"flash\"],\"kinds\":[\"note\"]," ++
            "\"range\":[0,46126080]}}",
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    try t.expectEqualStrings("", c.out.written());

    const before = try d.tmp.dir.readFileAlloc(std.testing.io, "doc.sjon", a, .limited(1 << 20));
    defer a.free(before);
    try t.expectEqualStrings(Doc.source, before);

    const after = try d.tmp.dir.readFileAlloc(std.testing.io, "edited.sjon", a, .limited(1 << 20));
    defer a.free(after);
    try t.expect(std.mem.indexOf(u8, after, ":key 36 :vel 110") == null);
    try t.expect(std.mem.indexOf(u8, after, ":key 60 :vel 90") != null);
}

// ---------------------------------------------------------------------------
// The transaction, the revision and the record
// ---------------------------------------------------------------------------

test "edit --ops: the Tide proposal's rename and reorder as ONE transaction" {
    // The acceptance's third row: the second operation names a section the
    // first one made, so it is planned over the first one's document.
    const a = t.allocator;
    const path = try Cli.repoPath(a, "docs/plans/tide/proposed.sjon");
    defer a.free(path);

    var c = try Cli.invoke(&.{ "tempura", "edit", path, "--ops", tide_ops });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    try t.expectEqualStrings("", c.err.written());

    // The corpus case's own document, byte for byte: what `edit --op`'s
    // rename, written to a file and reopened, then reordered gives
    // (`edit-tide-rename` into `edit-tide-reorder`).
    const committed = try repoBytes(a, "corpus/tide-rename-close-proposed/doc.sjon");
    defer a.free(committed);
    try t.expectEqualStrings(committed, c.out.written());
}

test "edit --ops: a refused step stops the whole transaction, and no document is written" {
    const a = t.allocator;
    const proposal = try repoBytes(a, "docs/plans/tide/proposed.sjon");
    defer a.free(proposal);
    var d = try Doc.of(proposal);
    defer d.deinit();
    const dest = try d.scratch("edited.sjon");
    defer a.free(dest);

    var c = try Cli.invoke(&.{ "tempura", "edit", d.path, "-o", dest, "--ops", tide_ops_refused });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.errors, c.code);
    try t.expectEqualStrings("", c.out.written());
    // Which step, and its own diagnostic — the rename that went through in
    // memory is nowhere.
    const said = c.err.written();
    try t.expect(std.mem.indexOf(
        u8,
        said,
        "step 2 of 2 was refused; no document was written",
    ) != null);
    try t.expect(std.mem.indexOf(u8, said, "edit_range_empty") != null);
    try t.expect(std.mem.indexOf(u8, said, "<the document step 2 planned over>") != null);
    try t.expectError(
        error.FileNotFound,
        d.tmp.dir.readFileAlloc(std.testing.io, "edited.sjon", a, .limited(1 << 20)),
    );
}

test "edit --expect: the revision the document must be at, for --op and --ops alike" {
    const a = t.allocator;
    const path = try Cli.repoPath(a, "docs/plans/tide/proposed.sjon");
    defer a.free(path);
    const committed = try repoBytes(a, "corpus/tide-rename-close-proposed/doc.sjon");
    defer a.free(committed);
    const elsewhere = "0" ** 64;

    // At the revision named — either case of letter — the edit goes through.
    const upper_rev = "355A24949144CB0E1E82B7A24B2DBBDB34DD9A266ACBA81C1EC36075025C10C3";
    for ([_][:0]const u8{ proposed_rev, upper_rev }) |rev| {
        var c = try Cli.invoke(&.{
            "tempura", "edit", path, "--ops", tide_ops, "--expect", rev,
        });
        defer c.deinit();
        try t.expectEqual(Cli.Exit.ok, c.code);
        try t.expectEqualStrings(committed, c.out.written());
    }
    // Any other revision: `plan_stale` naming both, before a step is
    // planned, and no document.
    const alone = "[" ++ tide_reorder ++ "]";
    for ([_][:0]const u8{ tide_ops, alone }) |ops| {
        var c = try Cli.invoke(&.{ "tempura", "edit", path, "--ops", ops, "--expect", elsewhere });
        defer c.deinit();
        try t.expectEqual(Cli.Exit.errors, c.code);
        try t.expectEqualStrings("", c.out.written());
        const said = c.err.written();
        try t.expect(std.mem.indexOf(u8, said, "plan_stale") != null);
        try t.expect(std.mem.indexOf(u8, said, proposed_rev) != null);
        try t.expect(std.mem.indexOf(u8, said, elsewhere) != null);
        // The ask is never read: the second `--ops` names a section the
        // proposal does not have, and nothing is said about it.
        try t.expect(std.mem.indexOf(u8, said, "edit_reference_dangling") == null);
    }

    // …and the same for the one `--op`.
    var one = try Cli.invoke(&.{
        "tempura", "edit", path, "--op", tide_rename, "--expect", elsewhere,
    });
    defer one.deinit();
    try t.expectEqual(Cli.Exit.errors, one.code);
    try t.expectEqualStrings("", one.out.written());
    try t.expect(std.mem.indexOf(u8, one.err.written(), "plan_stale") != null);
}

test "edit --record then --undo: the record puts the transaction's document back, while it is current" {
    const a = t.allocator;
    const proposal = try repoBytes(a, "docs/plans/tide/proposed.sjon");
    defer a.free(proposal);
    var d = try Doc.of(proposal);
    defer d.deinit();
    const committed = try repoBytes(a, "corpus/tide-rename-close-proposed/doc.sjon");
    defer a.free(committed);
    const edited = try d.scratch("edited.sjon");
    defer a.free(edited);
    const record = try d.scratch("tide.record.json");
    defer a.free(record);

    var first = try Cli.invoke(&.{
        "tempura", "edit", d.path, "--ops", tide_ops, "--record", record, "-o", edited,
    });
    defer first.deinit();
    try t.expectEqual(Cli.Exit.ok, first.code);
    try t.expectEqualStrings("", first.err.written());

    // What it wrote: the transaction's document, and the record of it.
    const written = try scratchBytes(&d, a, "edited.sjon");
    defer a.free(written);
    try t.expectEqualStrings(committed, written);
    const bytes = try scratchBytes(&d, a, "tide.record.json");
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const kept = parsed.value.object;
    try t.expectEqualStrings(proposed_rev, kept.get("before").?.string);
    try t.expectEqualStrings(
        &tempura.edit.revision.revision(committed),
        kept.get("after").?.string,
    );
    try t.expectEqual(@as(usize, 2), kept.get("ops").?.array.items.len);
    const original = kept.get("text").?.string;
    try t.expectEqual(@as(usize, 1899), original.len);

    // Undone to stdout, and undone to a file: the document the transaction
    // started from, byte for byte.
    var undone = try Cli.invoke(&.{ "tempura", "edit", edited, "--undo", record });
    defer undone.deinit();
    try t.expectEqual(Cli.Exit.ok, undone.code);
    try t.expectEqualStrings(proposal, original);
    try t.expectEqualStrings(original, undone.out.written());
    try t.expectEqualStrings("", undone.err.written());
    const restored = try d.scratch("restored.sjon");
    defer a.free(restored);
    var to_file = try Cli.invoke(&.{ "tempura", "edit", edited, "--undo", record, "-o", restored });
    defer to_file.deinit();
    try t.expectEqual(Cli.Exit.ok, to_file.code);
    try t.expectEqualStrings("", to_file.out.written());
    const back = try scratchBytes(&d, a, "restored.sjon");
    defer a.free(back);
    try t.expectEqualStrings(original, back);

    // The same record asked of the transaction's own `before` — the
    // document an undo leaves behind — is stale: the document's exit code,
    // both revisions named, nothing written.
    var twice = try Cli.invoke(&.{ "tempura", "edit", restored, "--undo", record });
    defer twice.deinit();
    try t.expectEqual(Cli.Exit.errors, twice.code);
    try t.expectEqualStrings("", twice.out.written());
    try t.expect(std.mem.indexOf(u8, twice.err.written(), "plan_stale") != null);
    try t.expect(std.mem.indexOf(u8, twice.err.written(), proposed_rev) != null);

    // …and so is it once the document has moved on by one further edit.
    const nudged = try d.scratch("nudged.sjon");
    defer a.free(nudged);
    var further = try Cli.invoke(&.{ "tempura", "edit", edited, "--op", nudge, "-o", nudged });
    defer further.deinit();
    try t.expectEqual(Cli.Exit.ok, further.code);
    var stale = try Cli.invoke(&.{ "tempura", "edit", nudged, "--undo", record });
    defer stale.deinit();
    try t.expectEqual(Cli.Exit.errors, stale.code);
    try t.expectEqualStrings("", stale.out.written());
    try t.expect(std.mem.indexOf(u8, stale.err.written(), "plan_stale") != null);
}

test "edit --record: the checked-in Tide record is what the verb writes now" {
    // `src/cli/testdata/tide-transaction.record.json` is what the CLI
    // golden `edit-tide-transaction-undo` undoes and what the node test
    // `transaction.test.js` reads: a fixture the verb itself produced, so
    // the verb is what keeps it honest.
    const a = t.allocator;
    const proposed = try repoBytes(a, "docs/plans/tide/proposed.sjon");
    defer a.free(proposed);
    var d = try Doc.of(proposed);
    defer d.deinit();
    const edited = try d.scratch("edited.sjon");
    defer a.free(edited);
    const record = try d.scratch("tide.record.json");
    defer a.free(record);

    var c = try Cli.invoke(&.{
        "tempura", "edit", d.path, "--ops", tide_ops, "--record", record, "-o", edited,
    });
    defer c.deinit();
    try t.expectEqual(Cli.Exit.ok, c.code);
    const written = try scratchBytes(&d, a, "tide.record.json");
    defer a.free(written);
    const checked = try repoBytes(a, "src/cli/testdata/tide-transaction.record.json");
    defer a.free(checked);
    try t.expectEqualStrings(checked, written);
}

test "edit --undo: a record that is not one, or is not there, is a usage error" {
    const a = t.allocator;
    const proposal = try repoBytes(a, "docs/plans/tide/proposed.sjon");
    defer a.free(proposal);
    var d = try Doc.of(proposal);
    defer d.deinit();

    // Not there.
    const absent = try d.scratch("nope.json");
    defer a.free(absent);
    var missing = try Cli.invoke(&.{ "tempura", "edit", d.path, "--undo", absent });
    defer missing.deinit();
    try t.expectEqual(Cli.Exit.usage, missing.code);
    try t.expectEqualStrings("", missing.out.written());
    try t.expect(std.mem.indexOf(u8, missing.err.written(), "could not read") != null);

    // Not JSON; not an object; no `after`; and a text that is not the
    // document its `before` names.
    const cases = [_]struct { text: []const u8, said: []const u8 }{
        .{ .text = "not json", .said = "it is not JSON" },
        .{ .text = "[1]", .said = "not a JSON object" },
        .{
            .text = "{\"before\":\"" ++ proposed_rev ++ "\",\"text\":\"x\"}",
            .said = "carries no \"after\"",
        },
        .{ .text = "{\"before\":\"" ++ proposed_rev ++ "\",\"after\":\"" ++ proposed_rev ++
            "\",\"text\":\"(timeline)\"}", .said = "does not hash" },
    };
    const record = try d.scratch("record.json");
    defer a.free(record);
    for (cases) |case| {
        try d.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "record.json", .data = case.text });
        var c = try Cli.invoke(&.{ "tempura", "edit", d.path, "--undo", record });
        defer c.deinit();
        try t.expectEqual(Cli.Exit.usage, c.code);
        try t.expectEqualStrings("", c.out.written());
        try t.expect(std.mem.indexOf(u8, c.err.written(), "not a transaction record") != null);
        try t.expect(std.mem.indexOf(u8, c.err.written(), case.said) != null);
    }
}

test "edit: --ops is an array of operations, one question at a time, with no --select of its own" {
    var d = try Doc.init();
    defer d.deinit();
    const rev = "355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3";
    const cases = [_]struct { argv: []const [:0]const u8, said: []const u8 }{
        .{
            .argv = &.{ "--op", "{\"op\":\"merge\",\"sel\":{}}", "--ops", tide_ops },
            .said = "three questions",
        },
        .{ .argv = &.{ "--ops", "{\"op\":\"merge\",\"sel\":{}}" }, .said = "is not a transaction" },
        .{ .argv = &.{ "--ops", "[]" }, .said = "an empty array" },
        .{ .argv = &.{ "--ops", "[{\"op\":\"merge\"}" }, .said = "not closed" },
        .{ .argv = &.{ "--ops", tide_ops, "--select", "{}" }, .said = "belong to `--op`" },
        .{ .argv = &.{ "--ops", tide_ops, "--dry-run" }, .said = "belong to `--op`" },
        .{ .argv = &.{ "--undo", "r.json", "--expect", rev }, .said = "belong to an edit" },
        .{ .argv = &.{ "--ops", tide_ops, "--expect", "nothex" }, .said = "takes a revision" },
    };
    for (cases) |case| {
        var argv: [3 + 8][:0]const u8 = undefined;
        argv[0] = "tempura";
        argv[1] = "edit";
        argv[2] = d.path;
        for (case.argv, 0..) |arg, i| argv[3 + i] = arg;
        var c = try Cli.invoke(argv[0 .. 3 + case.argv.len]);
        defer c.deinit();
        try t.expectEqual(Cli.Exit.usage, c.code);
        try t.expectEqualStrings("", c.out.written());
        try t.expect(std.mem.indexOf(u8, c.err.written(), case.said) != null);
    }
}

test "edit --op --record: one operation's record undoes the same way" {
    const a = t.allocator;
    var d = try Doc.init();
    defer d.deinit();
    const edited = try d.scratch("edited.sjon");
    defer a.free(edited);
    const record = try d.scratch("one.record.json");
    defer a.free(record);
    const op = "{\"op\":\"transpose\",\"sel\":{\"lanes\":[\"flash\"],\"kinds\":[\"note\"]}," ++
        "\"semitones\":12}";

    var first = try Cli.invoke(&.{
        "tempura", "edit", d.path, "--op", op, "--record", record, "-o", edited,
    });
    defer first.deinit();
    try t.expectEqual(Cli.Exit.ok, first.code);

    // The record carries the one operation as it was given.
    const bytes = try scratchBytes(&d, a, "one.record.json");
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const kept = parsed.value.object;
    const ops = kept.get("ops").?.array.items;
    try t.expectEqual(@as(usize, 1), ops.len);
    try t.expectEqual(@as(i64, 12), ops[0].object.get("semitones").?.integer);
    try t.expectEqualStrings(Doc.source, kept.get("text").?.string);

    var undone = try Cli.invoke(&.{ "tempura", "edit", edited, "--undo", record });
    defer undone.deinit();
    try t.expectEqual(Cli.Exit.ok, undone.code);
    try t.expectEqualStrings(Doc.source, undone.out.written());

    // …and with `--select` the operation recorded is the one that ran: the
    // flag merged into it.
    const merged_record = try d.scratch("merged.record.json");
    defer a.free(merged_record);
    const again = try d.scratch("again.sjon");
    defer a.free(again);
    var second = try Cli.invoke(&.{
        "tempura",     "edit",
        d.path,        "--op",
        "{\"op\":\"transpose\",\"semitones\":12}", "--select",
        "{\"lanes\":[\"flash\"],\"kinds\":[\"note\"]}", "--record",
        merged_record, "-o",
        again,
    });
    defer second.deinit();
    try t.expectEqual(Cli.Exit.ok, second.code);
    const merged_bytes = try scratchBytes(&d, a, "merged.record.json");
    defer a.free(merged_bytes);
    try t.expect(std.mem.indexOf(
        u8,
        merged_bytes,
        "\"ops\":[{\"op\":\"transpose\",\"semitones\":12,\"sel\":",
    ) != null);
    var undone_again = try Cli.invoke(&.{ "tempura", "edit", again, "--undo", merged_record });
    defer undone_again.deinit();
    try t.expectEqual(Cli.Exit.ok, undone_again.code);
    try t.expectEqualStrings(Doc.source, undone_again.out.written());
}
