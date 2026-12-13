//! `tempura.wasm` entry — static zones + the `tpr_*` export surface.
//!
//! The artifact is a pure function of its linear memory: no clock, no
//! loop, no filesystem. A host writes a document's text or a file's bytes
//! into a static zone, calls a `tpr_*` verb, and reads text or a packed
//! blob back (pacer's `drv_*` shape; the table is plan 10, "Wasm
//! exports"). One import rides in transitively —
//! `env.sjon_host_invoke_plugin`, SJON's executable-plugin dispatch —
//! and tempura documents never declare executable plugins, so a host
//! stubs it with `() => 0`, which SJON maps to a clean diagnostic rather
//! than a trap.
//!
//! Blob formats live in `TprAbi.zig`, natively tested; this file is zone
//! plumbing and lifecycle only.
//!
//! ## Memory zones
//!
//! ```
//! doc        1 MiB  ← host writes document text   (tpr_docPtr/tpr_docCap)
//! file       4 MiB  ← host writes .mid/.it bytes   (tpr_filePtr/tpr_fileCap)
//! op        64 KiB  ← host writes operation JSON,  (tpr_opPtr/tpr_opCap)
//!                     an action list, a transaction
//! text       4 MiB  → module writes the document   (tpr_textPtr/tpr_text)
//! out        4 MiB  → module writes actions, a     (tpr_outPtr/tpr_outCap)
//!                     score, a built file, or the
//!                     document's revision
//! timeline 256 KiB  → module writes 'TPTL'         (tpr_timelinePtr/tpr_timeline)
//! map      256 KiB  → module writes 'TPMP' or      (tpr_mapPtr/tpr_mapCap)
//!                     'TPOR'
//! playhead   4 KiB  → module writes 'TPPH'         (tpr_playheadPtr/tpr_at, tpr_atTick)
//! diags     64 KiB  → module writes 'TPDG'         (tpr_diagPtr/tpr_diagLen)
//! heap              ← the schema, the document, the derivation, the
//!                     format cores' values (std.heap.wasm_allocator)
//! ```
//!
//! The zones are `.bss`, so they cost the module file nothing and the
//! instance about thirteen megabytes of linear memory — which is the
//! right order for a tool that holds a whole `.it` and its document at
//! once. Every cap is readable (`tpr_docCap`, `tpr_fileCap`,
//! `tpr_opCap`, `tpr_outCap`), and a host that writes past one is
//! refused rather than truncated. RAISING a cap is a minor release;
//! lowering one, or re-typing a zone, is breaking.
//!
//! A `tpr_*` call that returns a LENGTH writes into exactly one zone and
//! the length is that zone's fill. Zero means "nothing to read" — not
//! loaded, refused, or over the zone's cap — and the `'TPDG'` blob says
//! which. EVERY zero says so: nothing loaded, an argument out of range,
//! the heap exhausted, a zone too small, or the verb's own report — each
//! `return 0` publishes its reason (`say`), so a host never reads the
//! previous call's report as this one's. A reason's storage is static,
//! so the heap running out is itself a thing that can be said.
//!
//! ## Lifecycle
//!
//! `tpr_load(len)`, `tpr_loadFile(kind, len)`, `tpr_attachAnchor(len)`,
//! `tpr_apply(len)`, `tpr_transaction(len)` and `tpr_undo()` return a status:
//!
//!   0 ok — the document is live and nothing is wrong with it;
//!   1 diagnostics — read the `'TPDG'` blob;
//!   2 bad call — a length over its cap, an unknown kind, or a verb that
//!       needs a document with none loaded (a host bug). The arguments
//!       are validated FIRST, so nothing changed: any previously loaded
//!       document, derivation and diagnostics stay live (pacer's
//!       `drv_load` rule);
//!   3 out of memory.
//!
//! **Status 1 still leaves the document LOADED.** That is where this
//! surface parts from pacer's, and it is tempura's discipline rather
//! than an accident: a defective score voids pacer's table because there
//! is nothing to evaluate, while `fromSource` and `derive` are total —
//! "the value is still built, because an editor has to show something"
//! (`time/derive.zig`). It is also what makes the browser round trip
//! work: a document whose `it/` dump needs its anchor's bytes loads with
//! `anchor_unavailable`, and the host then calls `tpr_attachAnchor` on
//! the live document and gets a clean reload. Only statuses 2 and 3
//! leave nothing behind, and 2 leaves what was there before.
//!
//! ## Anchors in the browser
//!
//! There is no filesystem here, so the resolver handed to every load is
//! an in-memory table holding at most one file: whatever
//! `tpr_attachAnchor` last verified. A resolver that is PRESENT and
//! cannot produce an anchor's bytes is `anchor_unavailable` (plan 02's
//! rule, `doc/Resolver.zig`) — so a by-reference anchor, and an inline
//! `it/` dump whose `(bin :at :len)` regions name a file, both say so
//! out loud in wasm until the host attaches the bytes. That is the
//! contract plan 10 states: a browser host inlines first, or attaches.
//!
//! `tpr_attachAnchor` verifies the bytes against the loaded document's
//! own `(anchor …)` declarations — `:size` and `:sha256`, `Resolver.verify`
//! — and reloads from the SAME source with them in hand. Bytes that
//! match no anchor are `anchor_mismatch` in the blob and the document is
//! left exactly as it was.
//!
//! ## Append-only
//!
//! The export set freezes at E3 together with `Diag.Code` and the blobs:
//! never remove or re-type an export; bump `tpr_abiVersion` if the
//! contract itself must change. `'TPMP'` and its `tpr_*` pair are an
//! APPEND in that sense (T1's map, plan 08's ruling), so the version
//! stays 1. So are `tpr_revision`, `tpr_transaction` and `tpr_undo` (the
//! Tide plan's revision-checked transaction): three more names at the end
//! of the table, 29 become 32, and nothing before them moves. So is
//! `tpr_exportScoreOrigins` (the versioned companion to `'TPMP'`): 32
//! become 33, appended, and the map's own bytes never read it.

const std = @import("std");
const sjon = @import("sjon");

const Diag = @import("Diag.zig");
const Schema = @import("Schema.zig");
const TprAbi = @import("TprAbi.zig");
const doc = @import("doc/doc.zig");
const time = @import("time/time.zig");
const edit = @import("edit/edit.zig");
const exporter = @import("export/export.zig");

const Playhead = time.Playhead;
const Derived = time.derive.Derived;

const gpa = std.heap.wasm_allocator;

// ---------------------------------------------------------------------------
// Caps
// ---------------------------------------------------------------------------

/// A timeline document's text. Generous against the hand-written case
/// and the derived one alike: an `it/` dump with its patterns as rows is
/// the big document, and `--patterns=bin` is the switch that keeps it
/// small when only the timeline tier is being edited.
const DOC_CAP: usize = 1 << 20;
/// One `.mid` or `.it` file. Bytes are sacred, so the whole file is
/// held: this is the anchor's ceiling as much as the reader's.
const FILE_CAP: usize = 4 << 20;
/// One operation as JSON — an ask, never content.
const OP_CAP: usize = 64 << 10;
/// The document read back. Bigger than `DOC_CAP` would be pointless (a
/// document that came back is a document that can go in again), so they
/// are deliberately different numbers for different jobs: `tpr_loadFile`
/// can produce a document larger than any a host would type.
const TEXT_CAP: usize = 4 << 20;
/// The one general-purpose out zone: a plan's actions, a pacer score, or
/// a built file's bytes. One at a time, and each verb says how much it
/// wrote.
const OUT_CAP: usize = 4 << 20;
/// `'TPTL'`. The blob is a SUMMARY of the derivation (`TprAbi`'s header:
/// the bar table rides as its shape, not as its entries), so this is
/// roomy for a document with thousands of tempo segments and hundreds of
/// lanes.
const TIMELINE_CAP: usize = 256 << 10;
/// `'TPMP'`. One record per emitted position: a score of a megabyte of
/// keys still fits here for the ordinary single-source record, and a map
/// past it is refused with its size said rather than truncated.
const MAP_CAP: usize = 256 << 10;
/// `'TPPH'` — one record plus its section-id tail.
const PLAYHEAD_CAP: usize = 4 << 10;
/// `'TPDG'`. A full zone still holds hundreds of diagnostics.
const DIAGS_CAP: usize = 64 << 10;

comptime {
    // The document text must stay parseable by SJON; the schema is
    // preloaded beside it, never prepended to it, so the whole budget is
    // the document's (pacer's assert, same reasoning).
    std.debug.assert(DOC_CAP <= sjon.Binary.MAX_FILE_SIZE);
    // A full diag zone still fits a useful report.
    std.debug.assert(DIAGS_CAP >= TprAbi.DIAGS_HEADER_LEN + 64 * (TprAbi.DIAG_RECORD_LEN + 256));
    // A position with a hundred overlapping sections still fits.
    std.debug.assert(PLAYHEAD_CAP >= TprAbi.PLAYHEAD_LEN + 100 * 4);
    // Every cap is reported through a u32 accessor.
    std.debug.assert(FILE_CAP <= std.math.maxInt(u32));
    std.debug.assert(OUT_CAP <= std.math.maxInt(u32));
    std.debug.assert(MAP_CAP <= std.math.maxInt(u32));
}

/// The status every lifecycle verb returns. See the header.
const Status = enum(u32) { ok = 0, diagnostics = 1, bad_call = 2, oom = 3 };

comptime {
    // The header's table IS the wire: a host switches on these numbers.
    std.debug.assert(@intFromEnum(Status.ok) == 0);
    std.debug.assert(@intFromEnum(Status.diagnostics) == 1);
    std.debug.assert(@intFromEnum(Status.bad_call) == 2);
    std.debug.assert(@intFromEnum(Status.oom) == 3);
    // `kindOf`'s two answers are `Doc.AnchorKind`'s own ordinals, so a
    // host that reads one from a `'TPTL'` lane record can hand it back.
    std.debug.assert(@intFromEnum(doc.AnchorKind.smf) == 0);
    std.debug.assert(@intFromEnum(doc.AnchorKind.it) == 1);
}

/// `kind` as the two lifecycle verbs spell it on the wire: 0 is a `.mid`,
/// 1 is a `.it`. `Doc.AnchorKind`'s own ordinals, so the wire and the
/// value agree by construction (the `comptime` block above pins it).
fn kindOf(kind: u32) ?doc.AnchorKind {
    return switch (kind) {
        0 => .smf,
        1 => .it,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Static zones
// ---------------------------------------------------------------------------

/// +1 slot for the sentinel SJON's parser requires.
var doc_buffer: [DOC_CAP + 1]u8 = undefined;
var file_buffer: [FILE_CAP]u8 = undefined;
var op_buffer: [OP_CAP]u8 = undefined;
var text_buffer: [TEXT_CAP]u8 = undefined;
var out_buffer: [OUT_CAP]u8 = undefined;
var timeline_buffer: [TIMELINE_CAP]u8 = undefined;
var map_buffer: [MAP_CAP]u8 = undefined;
var playhead_buffer: [PLAYHEAD_CAP]u8 = undefined;
var diags_buffer: [DIAGS_CAP]u8 = undefined;
var diags_len: u32 = 0;

/// The preloaded timeline vocabulary — parsed once, on the first load,
/// and held for the instance's lifetime (the wasm module is the host,
/// and a host owns exactly one `Schema`). It is the outermost ring of
/// the borrow nesting and is never torn down.
var schema: ?Schema = null;

/// Borrowed handle to `schema`, preloading on first use. Null only on
/// allocation failure, which a verb reports as `oom`.
fn liveSchema() ?*const Schema {
    if (schema == null) schema = Schema.load(gpa) catch return null;
    return &schema.?;
}

// ---------------------------------------------------------------------------
// The loaded document
// ---------------------------------------------------------------------------

/// Everything one loaded document owns.
///
/// Torn down in reverse of the borrow nesting: the derivation and the
/// result name strings in their own arenas, but an `it/` tier's `:raw`
/// and `data` regions are OFFSETS INTO `anchor_bytes`, so the attached
/// file outlives the document that reads it.
const State = struct {
    /// The document's own text, heap-owned — the thing `tpr_text`
    /// returns, the thing an edit is applied to, and the thing
    /// `pipeline.build` packs the essence out of (plan 04: what comes
    /// back is what a human wrote, not a re-derivation of it).
    source: [:0]u8,
    /// The attached anchor: the `:file` it answers to and its bytes.
    /// Both null until `tpr_attachAnchor` verifies a file.
    anchor_path: ?[]u8,
    anchor_bytes: ?[]u8,
    /// What the DUMP this document came out of left beside it, when one
    /// did — only `tpr_loadFile` builds a state with one (`FromDump`).
    from_dump: ?FromDump,
    result: doc.Result,
    derived: Derived,

    /// The document-stage report a host reads: the dump's when this
    /// document came out of a file, the load's otherwise.
    fn report(self: *const State) *const Diag.List {
        if (self.from_dump) |*d| return &d.report;
        return &self.result.diags;
    }

    /// The easing hints `tpr_exportScore` hands the exporter: the dump's,
    /// or none for a state built from text.
    fn hints(self: *const State) []const exporter.EaseHint {
        if (self.from_dump) |*d| return d.hints;
        return &.{};
    }

    fn deinit(self: *State) void {
        self.derived.deinit();
        self.result.deinit();
        if (self.from_dump) |*d| d.deinit();
        if (self.anchor_path) |p| gpa.free(p);
        if (self.anchor_bytes) |b| gpa.free(b);
        gpa.free(self.source);
        self.* = undefined;
    }
};

/// What a dump leaves beside the document it produced — the two facts
/// about the FILE that its text does not carry.
///
/// They live exactly as long as the state `tpr_loadFile` built. Every
/// other verb rebuilds a state from TEXT — `tpr_load`, `tpr_attachAnchor`
/// (the same text, read again) and `tpr_apply` (a new one) — and a text
/// carries no verdicts, which is the CLI's rule as well:
/// `tempura export-score song.it` passes the dump's hints, and `tempura
/// export-score d.sjon` over the dumped text passes none
/// (`cli/export_score.zig`'s header).
const FromDump = struct {
    /// The dump's report. `pipeline.dump` already carries the re-load's
    /// own diagnostics — it loads the text it assembled, which is the very
    /// text this state was rebuilt from — so it REPLACES `result.diags` in
    /// the `'TPDG'` blob rather than joining it, and nothing is said twice.
    report: Diag.List,
    /// `Dumped.easeHints`: plan 04's rule 2, the easing a stale curve lane
    /// kept, which a score of this file honours exactly as the CLI's does.
    /// In `arena`, lane names and easings too, so they outlive the dump.
    hints: []const exporter.EaseHint,
    arena: std.heap.ArenaAllocator,

    /// Take what outlives `dumped` out of it: the report MOVED (the dump
    /// is left an empty list), the hints COPIED into an arena of their
    /// own. `dumped` is still the caller's to deinit either way.
    fn take(dumped: *doc.pipeline.Dumped) error{OutOfMemory}!FromDump {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const kept = try dumped.easeHints(arena.allocator());
        const report = dumped.diags;
        dumped.diags = .init(gpa);
        return .{ .report = report, .hints = kept, .arena = arena };
    }

    fn deinit(self: *FromDump) void {
        self.report.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

var state: ?State = null;

/// The plan `tpr_plan` last produced and nobody has committed yet.
/// Dropped whenever the document changes underneath it, because an
/// address is where a node is and not which node it is (SJON §11.2) —
/// a plan made against one text is meaningless against another.
var pending: ?edit.Plan = null;

fn dropPending() void {
    if (pending) |*p| {
        p.deinit();
        pending = null;
    }
}

/// The last transaction that COMMITTED through `tpr_transaction`: the
/// document it started from and the revisions either side of it. What
/// `tpr_undo` gives back, once, while the document is still the one that
/// transaction left — and nothing a later `tpr_apply` or `tpr_load` has to
/// keep current, because the revision check is what refuses it.
var history: ?edit.History = null;

fn dropHistory() void {
    if (history) |*h| h.deinit();
    history = null;
}

fn unload() void {
    dropPending();
    if (state) |*s| {
        s.deinit();
        state = null;
    }
}

/// The live document, or null.
fn live() ?*State {
    if (state) |*s| return s;
    return null;
}

/// Build a whole `State` from an owned source and an owned anchor pair,
/// WITHOUT touching the live one. Every lifecycle verb goes through
/// here, so "validated before unload" holds for all three: the caller
/// swaps only once this returns.
///
/// Takes ownership of all three slices on success AND on failure — a
/// half-owned allocation at a boundary is how a wasm module leaks.
fn buildState(
    source: [:0]u8,
    anchor_path: ?[]u8,
    anchor_bytes: ?[]u8,
    from_dump: ?FromDump,
) error{OutOfMemory}!State {
    // A parameter is const, and the dump's half has to be DEINITED on the
    // failure path — so it is rebound here rather than cast away.
    var dumped = from_dump;
    errdefer {
        gpa.free(source);
        if (anchor_path) |p| gpa.free(p);
        if (anchor_bytes) |b| gpa.free(b);
        if (dumped) |*d| d.deinit();
    }
    const live_schema = liveSchema() orelse return error.OutOfMemory;

    var result = try loadDoc(gpa, live_schema, source, anchor_path, anchor_bytes);
    errdefer result.deinit();
    const derived = try time.derive.derive(gpa, &result.doc);
    return .{
        .source = source,
        .anchor_path = anchor_path,
        .anchor_bytes = anchor_bytes,
        .from_dump = dumped,
        .result = result,
        .derived = derived,
    };
}

/// `doc.fromSource` over this module's one-entry anchor table: the load
/// every document here is opened by — a lifecycle verb's `buildState`, and
/// the transaction's loader for the text a step produced.
///
/// One entry at most, and the resolver is always PRESENT: that is what
/// turns a file this instance cannot read into `anchor_unavailable` rather
/// than into silence (plan 10's row).
fn loadDoc(
    load_gpa: std.mem.Allocator,
    live_schema: *const Schema,
    source: [:0]const u8,
    anchor_path: ?[]u8,
    anchor_bytes: ?[]u8,
) error{OutOfMemory}!doc.Result {
    var entries: [1]doc.Memory.Entry = undefined;
    var table: doc.Memory = .{ .entries = entries[0..0] };
    if (anchor_path) |p| {
        entries[0] = .{ .path = p, .bytes = anchor_bytes.? };
        table = .{ .entries = entries[0..1] };
    }
    return doc.fromSource(load_gpa, live_schema, source, doc.memory(&table));
}

/// The file the live document is arranged around, borrowed for the length
/// of a transaction: a step's document is opened with the same anchor.
const Anchor = struct { path: ?[]u8, bytes: ?[]u8 };

/// The transaction's loader (`edit.transaction.Loader`): the load
/// `buildState` makes, over the text a step produced.
///
/// What this module says of a text is TWO reports, not one — the load's
/// and the derivation's (`install`) — so both are joined here: a document
/// can load clean and still fail to derive (a clip whose repeats reach
/// past the grid ceiling), and `tpr_transaction` answers `ok` only for a
/// document `tpr_load` would have answered `ok` for. The transaction
/// refuses a step whose document carries any error, so the derivation's
/// errors are what stop it, with their own words.
fn openHere(
    ctx: *const anyopaque,
    load_gpa: std.mem.Allocator,
    source: [:0]const u8,
) error{OutOfMemory}!*doc.Result {
    const anchor: *const Anchor = @ptrCast(@alignCast(ctx));
    const live_schema = liveSchema() orelse return error.OutOfMemory;
    const result = try load_gpa.create(doc.Result);
    errdefer load_gpa.destroy(result);
    result.* = try loadDoc(load_gpa, live_schema, source, anchor.path, anchor.bytes);
    errdefer result.deinit();

    var derived = try time.derive.derive(load_gpa, &result.doc);
    defer derived.deinit();
    for (derived.diags.items()) |d| {
        if (d.severity == .err) try result.diags.extend(&.{d});
    }
    return result;
}

/// The live document's state built over ANOTHER text. The anchor rides
/// across: an edit changes the document's text, not which file it is
/// arranged around. Takes ownership of `source`; the state it answers owns
/// all three, and on failure nothing is left and the live state is
/// untouched.
fn rebuild(s: *const State, source: [:0]u8) error{OutOfMemory}!State {
    var source_mine = true;
    errdefer if (source_mine) gpa.free(source);
    const path = if (s.anchor_path) |old| try gpa.dupe(u8, old) else null;
    var path_mine = true;
    errdefer if (path_mine) {
        if (path) |p| gpa.free(p);
    };
    const bytes = if (s.anchor_bytes) |old| try gpa.dupe(u8, old) else null;
    // From here `buildState` owns all three, on success and on failure alike.
    source_mine = false;
    path_mine = false;
    return buildState(source, path, bytes, null);
}

/// Swap a freshly built state in, encode its diagnostics, and answer.
fn install(next: State) u32 {
    unload();
    state = next;
    const s = &state.?;
    const sources = [_]TprAbi.DiagSource{
        .{ .stage = .document, .list = s.report() },
        .{ .stage = .derivation, .list = &s.derived.diags },
    };
    diags_len = @intCast(TprAbi.encodeDiags(&sources, &diags_buffer).len);
    // The encoder truncates by design and never overruns: the zone's
    // fill is what a host reads, so the border is where that is pinned.
    std.debug.assert(diags_len <= DIAGS_CAP);
    const bad = s.report().hasErrors() or s.derived.diags.hasErrors();
    return @intFromEnum(if (bad) Status.diagnostics else Status.ok);
}

/// Write one list of diagnostics into the zone, replacing whatever a
/// load left there. The query verbs use this: a `tpr_plan` that refused
/// says why, and the load's report is stale the moment it does.
fn publishDiags(stage: TprAbi.Stage, list: *const Diag.List) void {
    const sources = [_]TprAbi.DiagSource{.{ .stage = stage, .list = list }};
    diags_len = @intCast(TprAbi.encodeDiags(&sources, &diags_buffer).len);
    std.debug.assert(diags_len <= DIAGS_CAP);
}

/// Copy `bytes` into `zone` and answer its length, or 0 when the zone
/// cannot hold it. A zone never silently truncates: a host reading a
/// short blob would read a wrong one.
fn fill(zone: []u8, bytes: []const u8) u32 {
    if (bytes.len > zone.len) return 0;
    @memcpy(zone[0..bytes.len], bytes);
    // Every zone's cap is reported through a u32 accessor (the `comptime`
    // block under the caps), so the fill is one too.
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    return @intCast(bytes.len);
}

/// `fill`, with every outcome SAID. `also` is the verb's own report, or
/// null for a verb that has none (`tpr_text`): it is published when the
/// answer fits, and published together with the refusal when it does
/// not — a build the out zone could not hold still says what the build
/// found.
fn fillOrSay(zone: []u8, bytes: []const u8, what: []const u8, also: ?*const Diag.List) u32 {
    if (bytes.len > zone.len) return tooBig(what, bytes.len, zone.len, also);
    if (also) |list| publishDiags(.operation, list);
    return fill(zone, bytes);
}

/// The reason a zone could not hold an answer, said; answers 0.
fn tooBig(what: []const u8, len: usize, cap: usize, also: ?*const Diag.List) u32 {
    return say(also, "the {s} is {d} bytes and its zone holds {d}; nothing was written", .{
        what,
        len,
        cap,
    });
}

/// The reason for a verb that needs a document and has none; answers 0.
fn notLoaded() u32 {
    return say(null, "no document is loaded (tpr_load or tpr_loadFile first)", .{});
}

/// The reason for a verb the heap gave out under; answers 0.
fn outOfMemory(doing: []const u8) u32 {
    return say(null, "out of memory while {s}; nothing was written", .{doing});
}

/// Static scratch for `say`'s one diagnostic — its list, its entry and
/// its message — so saying why a call answered nothing never needs the
/// heap, and "the heap ran out" is a reason that can be said.
var reason_scratch: [4096]u8 = undefined;

/// Publish why a length-returning verb answered 0, and answer 0 — the
/// header's promise that a zero is explained by the `'TPDG'` blob, kept
/// at every `return 0` rather than at most of them.
///
/// The reason is `sjon_diagnostic`, stage `.operation`, span `0..0`:
/// "this zone is too small", "nothing is loaded" and "the heap ran out"
/// belong to the HOST's vocabulary, which has no tempura code of its own
/// (the code `Op.fromJson` and `apply` use for the same reason), and none
/// is a fact about any text. `also` rides AFTER the reason, so a report
/// long enough to fill the zone loses its own tail and never the reason
/// (`encodeDiags` drops what does not fit, in order).
fn say(also: ?*const Diag.List, comptime fmt: []const u8, args: anytype) u32 {
    var fba: std.heap.FixedBufferAllocator = .init(&reason_scratch);
    var reason: Diag.List = .init(fba.allocator());
    defer reason.deinit();
    // Every message is a sentence and some numbers — a few hundred bytes
    // of a 4 KiB scratch — so this does not fail; were it to, the blob
    // still holds `also` (or nothing), never the previous call's report.
    reason.add(.sjon_diagnostic, .err, .{ .start = 0, .end = 0 }, fmt, args) catch {};

    var sources: [2]TprAbi.DiagSource = undefined;
    sources[0] = .{ .stage = .operation, .list = &reason };
    var n: usize = 1;
    if (also) |list| {
        sources[1] = .{ .stage = .operation, .list = list };
        n = 2;
    }
    diags_len = @intCast(TprAbi.encodeDiags(sources[0..n], &diags_buffer).len);
    std.debug.assert(diags_len <= DIAGS_CAP);
    return 0;
}

// ---------------------------------------------------------------------------
// Exports — the handshake and the zones
// ---------------------------------------------------------------------------

/// The ABI generation this module implements. A host reads it first and
/// refuses a module it does not know.
export fn tpr_abiVersion() u32 {
    return 1;
}

/// The doc zone: `DOC_CAP` bytes (1 MiB) the host writes a document's
/// text into before `tpr_load`. Static, so the address never moves; the
/// module reads it only during the `tpr_load` that names its length, and
/// copies what it keeps.
export fn tpr_docPtr() [*]u8 {
    return &doc_buffer;
}

/// The doc zone's capacity, `DOC_CAP`: the longest text `tpr_load`
/// takes. A longer length is status 2 and nothing changes.
export fn tpr_docCap() u32 {
    return DOC_CAP;
}

/// The file zone: `FILE_CAP` bytes (4 MiB) the host writes a `.mid` or a
/// `.it` into before `tpr_loadFile` or `tpr_attachAnchor`. Static; read
/// only during the call that names its length, and copied, so the host
/// may reuse it at once.
export fn tpr_filePtr() [*]u8 {
    return &file_buffer;
}

/// The file zone's capacity, `FILE_CAP`: the largest file either call
/// takes. A longer length is status 2 and nothing changes.
export fn tpr_fileCap() u32 {
    return FILE_CAP;
}

/// The op zone: `OP_CAP` bytes (64 KiB) the host writes an operation, an
/// action list or a transaction into before `tpr_plan`, `tpr_apply` or
/// `tpr_transaction`. Static; read only during that call.
export fn tpr_opPtr() [*]u8 {
    return &op_buffer;
}

/// The op zone's capacity, `OP_CAP`. A longer length is a refusal, said
/// in the `'TPDG'` blob (`tpr_plan`) or status 2 (`tpr_apply`).
export fn tpr_opCap() u32 {
    return OP_CAP;
}

/// The text zone: where `tpr_text` writes the document, `TEXT_CAP` bytes
/// (4 MiB). The host reads it; its contents are valid until the next
/// `tpr_text` writes it.
export fn tpr_textPtr() [*]const u8 {
    return &text_buffer;
}

/// The out zone: where `tpr_plan`, `tpr_revision`, `tpr_exportScore` and
/// `tpr_build` write, `OUT_CAP` bytes (4 MiB) shared by all four. The host
/// reads it; an answer is valid until the next of them writes it.
export fn tpr_outPtr() [*]const u8 {
    return &out_buffer;
}

/// The out zone's capacity, `OUT_CAP`: the longest plan, score or file a
/// call hands back. A longer one is 0 and a reason in the `'TPDG'` blob.
/// (A revision is always 64 bytes.)
export fn tpr_outCap() u32 {
    return OUT_CAP;
}

/// The timeline zone: `'TPTL'` as `tpr_timeline` wrote it,
/// `TIMELINE_CAP` bytes (256 KiB). Valid until the next `tpr_timeline`.
export fn tpr_timelinePtr() [*]const u8 {
    return &timeline_buffer;
}

/// The map zone: `'TPMP'` as `tpr_exportScoreMap` wrote it, or `'TPOR'` as
/// `tpr_exportScoreOrigins` did, `MAP_CAP` bytes (256 KiB). Valid until
/// the next one of either — the two companions share the zone, so a host
/// reads (or copies) the map before asking for the origins.
export fn tpr_mapPtr() [*]const u8 {
    return &map_buffer;
}

/// The map zone's capacity, `MAP_CAP`: the largest map or companion the
/// verbs hand back. Past it the answer is 0 and a reason in the `'TPDG'`
/// blob.
export fn tpr_mapCap() u32 {
    return MAP_CAP;
}

/// The playhead zone: `'TPPH'` as `tpr_at` or `tpr_atTick` wrote it,
/// `PLAYHEAD_CAP` bytes (4 KiB). Valid until the next of either.
export fn tpr_playheadPtr() [*]const u8 {
    return &playhead_buffer;
}

/// The diagnostics zone: `'TPDG'`, `DIAGS_CAP` bytes (64 KiB), rewritten
/// by every lifecycle verb that reports and by every zero-length answer
/// (the header) — so it explains the call just made, and is valid until
/// the next call that writes it. `tpr_diagLen` says how much is there.
export fn tpr_diagPtr() [*]const u8 {
    return &diags_buffer;
}

/// How many bytes of the diagnostics zone the last report filled: 0
/// before any call has published one, and never past `DIAGS_CAP` — the
/// encoder drops the records that do not fit, and its count says so.
export fn tpr_diagLen() u32 {
    return diags_len;
}

// ---------------------------------------------------------------------------
// Exports — lifecycle
// ---------------------------------------------------------------------------

/// A document's text at `tpr_docPtr`. See the header for the statuses
/// and for why status 1 still leaves the document loaded.
export fn tpr_load(len: u32) u32 {
    if (len > DOC_CAP) return @intFromEnum(Status.bad_call);
    doc_buffer[len] = 0;
    const source = gpa.dupeZ(u8, doc_buffer[0..len]) catch
        return @intFromEnum(Status.oom);
    const next = buildState(source, null, null, null) catch
        return @intFromEnum(Status.oom);
    return install(next);
}

/// `.mid` or `.it` bytes at `tpr_filePtr`. The dump happens HERE — plan
/// 10's row — so a browser host hands over a file and reads a document
/// back with `tpr_text`.
///
/// The bytes are kept as the attached anchor, because an `it/` dump's
/// `(bin :at :len)` regions are offsets into them: a `tpr_loadFile` is a
/// load with the anchor already attached, and the document it produces
/// reloads in a fresh instance through `tpr_load` + `tpr_attachAnchor`
/// with the same bytes.
export fn tpr_loadFile(kind: u32, len: u32) u32 {
    if (len > FILE_CAP) return @intFromEnum(Status.bad_call);
    const anchor_kind = kindOf(kind) orelse return @intFromEnum(Status.bad_call);
    const live_schema = liveSchema() orelse return @intFromEnum(Status.oom);

    const bytes = gpa.dupe(u8, file_buffer[0..len]) catch
        return @intFromEnum(Status.oom);
    var owned = true;
    defer if (owned) gpa.free(bytes);

    var dumped = doc.pipeline.dump(gpa, live_schema, bytes, anchor_kind, .{}) catch
        return @intFromEnum(Status.oom);
    // Only the TEXT survives the dump as a document: the state is rebuilt
    // from it the way `tpr_load` rebuilds from a host's text, so one
    // document shape reaches every query and the dump→reload round trip
    // is exercised on every call rather than only in a test.
    const source = gpa.dupeZ(u8, dumped.text) catch {
        dumped.deinit();
        return @intFromEnum(Status.oom);
    };
    const path = gpa.dupe(u8, doc.pipeline.defaultFile(anchor_kind)) catch {
        gpa.free(source);
        dumped.deinit();
        return @intFromEnum(Status.oom);
    };
    // …and beside it, what the text cannot carry: the dump's report — the
    // whole story of the read, the carrier, the reconciliation and the
    // re-load, whose loss would make a corrupt residue silent — and the
    // easing hints a stale curve lane kept, without which this module's
    // score of the file would not be `tempura export-score`'s.
    const from_dump = FromDump.take(&dumped) catch {
        gpa.free(source);
        gpa.free(path);
        dumped.deinit();
        return @intFromEnum(Status.oom);
    };
    dumped.deinit();

    owned = false;
    const next = buildState(source, path, bytes, from_dump) catch
        return @intFromEnum(Status.oom);
    return install(next);
}

/// The bytes of the loaded document's `(anchor …)` at `tpr_filePtr`,
/// checked against its `:size` and `:sha256`.
///
/// Bytes that match no anchor are `anchor_mismatch` and the document is
/// left exactly as it was — the same "nothing changed" a bad call gets,
/// with a diagnostic instead of silence, because handing over the wrong
/// file is a thing a user does and not only a host bug.
export fn tpr_attachAnchor(len: u32) u32 {
    if (len > FILE_CAP) return @intFromEnum(Status.bad_call);
    const s = live() orelse return @intFromEnum(Status.bad_call);
    const bytes = file_buffer[0..len];

    const matched: ?[]const u8 = for (s.result.doc.anchors) |a| {
        const size = a.size orelse continue;
        const digest = a.sha256 orelse continue;
        if (doc.verify(bytes, size, digest)) break a.file;
    } else null;

    const file = matched orelse {
        var report: Diag.List = .init(gpa);
        defer report.deinit();
        report.add(
            .anchor_mismatch,
            .err,
            .{ .start = 0, .end = 0 },
            "these {d} bytes match no (anchor …) of the loaded document; the document was left " ++
                "as it was",
            .{len},
        ) catch return @intFromEnum(Status.oom);
        publishDiags(.document, &report);
        return @intFromEnum(Status.diagnostics);
    };

    // Reload from the SAME source with the bytes in hand — the anchor
    // is not a property of the document's text, so the text does not
    // change and every offset it carries now names something.
    const source = gpa.dupeZ(u8, s.source) catch return @intFromEnum(Status.oom);
    const path = gpa.dupe(u8, file) catch {
        gpa.free(source);
        return @intFromEnum(Status.oom);
    };
    const owned_bytes = gpa.dupe(u8, bytes) catch {
        gpa.free(source);
        gpa.free(path);
        return @intFromEnum(Status.oom);
    };
    const next = buildState(source, path, owned_bytes, null) catch
        return @intFromEnum(Status.oom);
    return install(next);
}

// ---------------------------------------------------------------------------
// Exports — reading the document back
// ---------------------------------------------------------------------------

/// The current document at `tpr_textPtr`, or 0 when nothing is loaded.
///
/// The document's own SOURCE — what was loaded, what a dump assembled,
/// or what an edit produced with its layout preserved — and never a
/// re-print of it: the essence exists so that "what comes back out is
/// the document a human wrote and not a re-derivation of it"
/// (`residue/essence.zig`), and canonicalising here would throw away
/// every comment the carrier went to the trouble of keeping.
export fn tpr_text() u32 {
    const s = live() orelse return notLoaded();
    return fillOrSay(&text_buffer, s.source, "document", null);
}

/// `'TPTL'` at `tpr_timelinePtr`: the derivation as a packed blob. 0
/// when nothing is loaded or the blob is past `TIMELINE_CAP`, and the
/// `'TPDG'` blob says which.
export fn tpr_timeline() u32 {
    const s = live() orelse return notLoaded();
    const blob = TprAbi.encodeTimeline(&s.derived, &timeline_buffer) catch {
        const len = TprAbi.timelineEncodedLen(&s.derived);
        return tooBig("timeline", len, TIMELINE_CAP, null);
    };
    // Never partial, never past the zone: the encoder refused instead.
    std.debug.assert(blob.len <= TIMELINE_CAP);
    return @intCast(blob.len);
}

/// `'TPPH'` at `tpr_playheadPtr`: where `seconds` lands, after the end
/// behaviour. A clock no map can answer for — a NaN, an infinity, a
/// value past the tick ceiling — comes back as a REFUSAL record rather
/// than as a position nobody asked for. 0 when nothing is loaded, the
/// heap ran out, or the record is past `PLAYHEAD_CAP` (more overlapping
/// sections than its tail holds), and the `'TPDG'` blob says which.
export fn tpr_at(seconds: f64) u32 {
    const s = live() orelse return notLoaded();
    var pos = Playhead.at(gpa, &s.derived, seconds) catch |err| switch (err) {
        error.OutOfMemory => return outOfMemory("placing the playhead"),
        error.TickOverflow, error.NonFiniteTime => |guard| {
            const blob = TprAbi.encodeRefusal(.of(guard), &playhead_buffer) catch
                return tooBig("refusal", TprAbi.PLAYHEAD_LEN, PLAYHEAD_CAP, null);
            return @intCast(blob.len);
        },
    };
    defer pos.deinit(gpa);
    return playheadRecord(pos);
}

/// The same answer, asked by TICK — the query an editor makes when the
/// playhead was dragged on the grid rather than on the clock. A tick is
/// already on the grid, so neither host guard can fire and the record is
/// never a refusal. 0 as for `tpr_at`, said the same way.
export fn tpr_atTick(tick: i64) u32 {
    const s = live() orelse return notLoaded();
    var pos = Playhead.atTick(gpa, &s.derived, tick) catch
        return outOfMemory("placing the playhead");
    defer pos.deinit(gpa);
    return playheadRecord(pos);
}

/// `pos` as a `'TPPH'` record in the playhead zone, answering its length,
/// or 0 with the reason said when the zone cannot hold its section tail.
fn playheadRecord(pos: Playhead.Position) u32 {
    const blob = TprAbi.encodePlayhead(pos, &playhead_buffer) catch
        return tooBig("position", TprAbi.playheadEncodedLen(pos), PLAYHEAD_CAP, null);
    std.debug.assert(blob.len <= PLAYHEAD_CAP);
    return @intCast(blob.len);
}

/// The snapping helper. `grid` is `Playhead.SnapGrid`'s ordinal; an
/// ordinal this module does not know, or no document, answers with the
/// tick unchanged — a snap is a nudge, and refusing to move is the one
/// answer that cannot be wrong.
export fn tpr_snap(tick: i64, grid: u32, swing: f64) i64 {
    const s = live() orelse return tick;
    if (grid >= @typeInfo(Playhead.SnapGrid).@"enum".fields.len) return tick;
    return Playhead.snap(&s.derived, tick, @enumFromInt(grid), swing);
}

// ---------------------------------------------------------------------------
// Exports — the edit engine
// ---------------------------------------------------------------------------

/// One operation as JSON at `tpr_opPtr` (the `--op` grammar,
/// `edit/edit.zig`'s header) → the actions as JSON at `tpr_outPtr`,
/// exactly `Plan.text()`. Returns their length.
///
/// A REFUSED plan is `"[]\n"` — three bytes, the empty action list, with
/// the reason in the `'TPDG'` blob — because that is what `Plan.text()`
/// spells for a plan with no actions, and inventing a second spelling
/// for "nothing to do" would be a second thing for a host to handle. A
/// length of 0 means only that there was nothing to answer WITH: nothing
/// loaded, the ask was not an operation at all, or the actions did not
/// fit `tpr_outCap`. The blob tells the two apart, and so does `pending`
/// — see below.
///
/// A plan that was NOT refused is HELD: `tpr_apply(0)` commits the very
/// actions this call handed back, so an editor plans, shows the actions,
/// and applies without the document moving underneath them. A refused
/// plan, and one whose actions the out zone could not hold, are NOT held
/// — there is nothing a host could have looked at — so the `tpr_apply(0)`
/// that follows either is a bad call rather than a silent commit.
export fn tpr_plan(len: u32) u32 {
    if (len > OP_CAP) return say(null, "the operation is {d} bytes and its zone holds {d}; " ++
        "nothing was planned", .{ len, OP_CAP });
    const s = live() orelse return notLoaded();
    dropPending();

    // Null: the ask was not an operation, and `planOp` said so already.
    var p = (planOp(s, op_buffer[0..len]) catch return outOfMemory("planning")) orelse
        return 0;
    const text = p.text(gpa) catch {
        p.deinit();
        return outOfMemory("spelling the plan");
    };
    defer gpa.free(text);

    // The zone first: a plan the host cannot read is a plan it must not
    // be able to commit either. `fillOrSay` publishes the plan's own
    // diagnostics either way — behind the zone's refusal when there is
    // one, which is then the first thing the blob says.
    const written = fillOrSay(&out_buffer, text, "plan", &p.diags);
    if (written == 0) {
        p.deinit();
        return 0;
    }
    // Held only if there is something to commit — `Plan.committable`, the
    // CLI's own rule, spelled once in the edit engine. A refusal's actions
    // are `[]` and the diagnostics above say why.
    if (!p.committable()) {
        p.deinit();
        return written;
    }
    pending = p;
    return written;
}

/// The first byte that is not whitespace, or 0 for an empty payload —
/// which of `tpr_apply`'s textual spellings arrived. `[` and `{` are the
/// only two answers a well-formed payload gives; anything else falls
/// through to the operation reader, whose complaint about it is the one a
/// host wants to read. A `{` is then either an operation or a handed-back
/// list, told apart by its `"actions"` member.
fn firstToken(payload: []const u8) u8 {
    for (payload) |c| {
        if (!std.ascii.isWhitespace(c)) return c;
    }
    return 0;
}

/// Plan `op_json` against the live document, through `edit.planJson` —
/// the one call the CLI and the corpus runner plan through too. Null =
/// the ask was not an operation and the reasons are already in the zone.
///
/// The CLI's load gate (`edit.blocksEdit`) is NOT applied: this surface
/// plans over whatever loaded, as it always has, and whether it should
/// refuse as `tempura edit` does is a ruling filed in plan 12 ("Filed,
/// not fixed").
fn planOp(s: *State, op_json: []const u8) error{OutOfMemory}!?edit.Plan {
    var planned = try edit.planJson(gpa, &s.result.doc, s.source, &s.result.map, op_json);
    switch (planned) {
        .plan => |p| return p,
        .not_an_op => |*reasons| {
            publishDiags(.operation, reasons);
            planned.deinit();
            return null;
        },
    }
}

/// Commit an edit and re-load the document; `tpr_text()` reads it back.
///
/// Three payloads, told apart by the first token at `tpr_opPtr` — plan
/// 10's row is "actions as JSON → the document re-loaded", and the other
/// two are what a host actually has in hand at the moment it wants to
/// commit:
///
///   * `len == 0` — commit the plan `tpr_plan` last produced. The
///     cheapest path, and the only one that cannot have drifted: the
///     actions are the ones the host is looking at.
///   * a JSON ARRAY — an action list, read back with
///     `edit.fromActionsJson`. Plan 10's spelling, and the one an editor
///     needs when it showed the plan and the author struck a line out:
///     the elements are kept verbatim and only the three facts `apply`
///     sequences by (the operation, `"root"`+`"path"`, `"index"`) are
///     read out of them.
///   * a JSON OBJECT — one operation in the `--op` grammar, planned and
///     applied in a single call (the CLI's `edit --op`); or, when it
///     carries an `"actions"` member, that list beside the revision it was
///     made at: `{"revision": "<64 hex>", "actions": […]}`, what
///     `Tempura.plan()`'s result hands a host to give back.
///
/// An action list is read against the CURRENT document, so a host that
/// edited the text underneath a plan gets whatever those addresses now
/// name: "a path plus a root is an address, and an address is where a
/// node is, not which node it is" (SJON §11.2). That is the risk the
/// spelling carries, and `len == 0` is the spelling that does not. So is
/// a list handed back WITH its revision: against any other text it is
/// `plan_stale` — status 1, both revisions in the blob, the document
/// untouched — and a bare array keeps committing the way it always has.
///
/// A plan that was REFUSED never reaches the document: status 1, the
/// reason in the `'TPDG'` blob, and the document exactly as it was.
export fn tpr_apply(len: u32) u32 {
    if (len > OP_CAP) return @intFromEnum(Status.bad_call);
    const s = live() orelse return @intFromEnum(Status.bad_call);

    var planned: ?edit.Plan = null;
    defer if (planned) |*p| p.deinit();
    const p: *const edit.Plan = if (len == 0) blk: {
        break :blk if (pending) |*held| held else return @intFromEnum(Status.bad_call);
    } else blk: {
        const payload = op_buffer[0..len];
        const scan: edit.scan.Scan = .{ .src = payload };
        const token = firstToken(payload);
        // A list — or a list beside its revision: an object WITH "actions".
        const list = token == '[' or
            (token == '{' and scan.member(scan.skipWs(0), "actions") != null);
        planned = if (list)
            edit.fromHandedJson(gpa, payload) catch return @intFromEnum(Status.oom)
        else
            planOp(s, payload) catch return @intFromEnum(Status.oom);
        break :blk if (planned) |*fresh| fresh else return @intFromEnum(Status.diagnostics);
    };

    // BEFORE the document is touched. `edit.apply` over an empty action
    // list hands the source straight back, so a refusal that got this
    // far would install an identical document and report success.
    if (!p.committable()) {
        publishDiags(.operation, &p.diags);
        return @intFromEnum(Status.diagnostics);
    }

    var applied = edit.apply(gpa, s.source, p) catch return @intFromEnum(Status.oom);
    const source = gpa.dupeZ(u8, applied.text) catch {
        applied.deinit();
        return @intFromEnum(Status.oom);
    };
    const spliced = applied.diags.hasErrors();
    // The splice's own complaints, not the plan's: SJON refusing an edit
    // is a different fact from the planner refusing to plan one, and a
    // host that sees status 1 here reads the blob for which.
    if (spliced) publishDiags(.operation, &applied.diags);
    applied.deinit();
    if (spliced) {
        gpa.free(source);
        return @intFromEnum(Status.diagnostics);
    }

    const next = rebuild(s, source) catch return @intFromEnum(Status.oom);
    return install(next);
}

// ---------------------------------------------------------------------------
// Exports — the transaction
// ---------------------------------------------------------------------------

/// The live document's revision (`edit.revision`): the SHA-256 of its
/// bytes as 64 lowercase hex characters, at `tpr_outPtr`, NUL-terminated.
/// Answers 64 — or 0 with the reason in the `'TPDG'` blob when nothing is
/// loaded.
///
/// A host computes the same 64 characters itself (`crypto.createHash` over
/// the text `tpr_text` gave it), so this is the module naming the revision
/// of what it holds: what a host writes as a transaction's `"revision"`,
/// and what `Tempura.plan()` reports beside a plan for a host that hands
/// the actions back later.
///
/// It writes the OUT zone: read a plan's actions (`tpr_plan`) before
/// asking for the revision.
export fn tpr_revision() u32 {
    const s = live() orelse return notLoaded();
    const hex = edit.revision.revision(s.source);
    out_buffer[hex.len] = 0;
    return fill(&out_buffer, &hex);
}

/// Several operations as ONE transaction. The payload at `tpr_opPtr` is a
/// JSON object, at most `OP_CAP` bytes (64 KiB) — a longer length is a
/// bad call:
///
///     {"ops": [<operation>…], "revision": "<64 hex>"}
///
/// `"ops"` is the `--op` grammar, in order, and never empty; `"revision"`
/// is optional and names the revision the document must be at (`tpr_revision`
/// spells one). Each operation is planned over the document the one before
/// it PRODUCED — reopened from its own text, as `tpr_apply` reloads — and
/// the document is committed only if every step's opens clean, which here
/// means loading with no error and deriving with none.
///
/// Returns a `Status`. `ok`: the live document is the transaction's, and
/// the module remembers the transaction for `tpr_undo`. `diagnostics`: a
/// step was refused, did not open, or the revision did not match — the
/// `'TPDG'` blob names the step, then carries that step's diagnostics, and
/// the live document is untouched (a plan held from `tpr_plan` is dropped
/// with it). `bad_call`: the payload is not that object, or nothing is
/// loaded. `oom`.
export fn tpr_transaction(len: u32) u32 {
    if (len > OP_CAP) return @intFromEnum(Status.bad_call);
    const s = live() orelse return @intFromEnum(Status.bad_call);
    var ask = switch (edit.transaction.readAsk(gpa, op_buffer[0..len]) catch
        return @intFromEnum(Status.oom))
    {
        .ask => |read| read,
        .bad => return @intFromEnum(Status.bad_call),
    };
    defer ask.deinit(gpa);
    // From here the document may change, so a plan held against it is spent.
    dropPending();

    const anchor: Anchor = .{ .path = s.anchor_path, .bytes = s.anchor_bytes };
    var outcome = edit.run(gpa, s.source, ask.ops, .{
        .loader = .{ .ctx = &anchor, .load = openHere },
        .opened = &s.result,
        .expect = ask.expect,
    }) catch return @intFromEnum(Status.oom);
    defer outcome.deinit();

    switch (outcome) {
        // The step, then its own diagnostics — `say` publishes its reason
        // first and `also` after it.
        .refused => |*r| {
            _ = say(&r.diags, "step {d} of {d} {s}; the document is as it was", .{
                r.step + 1, ask.ops.len, r.why.says(),
            });
            return @intFromEnum(Status.diagnostics);
        },
        .done => |*d| {
            // Validated before unload: the new document, and what is
            // remembered of the transaction, exist before the live one goes.
            const source = gpa.dupeZ(u8, d.text) catch return @intFromEnum(Status.oom);
            var next = rebuild(s, source) catch return @intFromEnum(Status.oom);
            const kept = d.history(gpa, s.source) catch {
                next.deinit();
                return @intFromEnum(Status.oom);
            };
            dropHistory();
            history = kept;
            return install(next);
        },
    }
}

/// One step back: the document as it was before the last transaction that
/// COMMITTED through `tpr_transaction`. No payload. Returns a `Status`:
/// `diagnostics` with `plan_stale` when the live document is no longer the
/// one that transaction left — the document untouched; `bad_call` when no
/// transaction is remembered; otherwise the state built from the
/// remembered text is installed — through `buildState`, as `tpr_apply`
/// installs, the anchor riding across — and `install`'s status answered.
///
/// One level, and no redo: the module remembers ONE transaction, replaced
/// by the next that commits. The memory is KEPT after a successful undo
/// rather than dropped, because the revision check is what makes a second
/// `tpr_undo` safe: the document now stands at the transaction's `before`,
/// so the same call is `plan_stale` and nothing happens.
export fn tpr_undo() u32 {
    const s = live() orelse return @intFromEnum(Status.bad_call);
    const kept = if (history) |*h| h else return @intFromEnum(Status.bad_call);
    // The check and the answer are one call (`edit.undo`): there is no
    // moment between asking whether the document is current and restoring.
    var restored = (edit.undo(gpa, kept, s.source) catch
        return @intFromEnum(Status.oom)) orelse
        return undoStale(kept, s.source);
    defer restored.deinit();

    const source = gpa.dupeZ(u8, restored.text) catch return @intFromEnum(Status.oom);
    const next = rebuild(s, source) catch return @intFromEnum(Status.oom);
    return install(next);
}

/// `tpr_undo`'s refusal, said: `plan_stale`, naming the revision the
/// transaction left and the one the document is at. Answers
/// `Status.diagnostics` with the document untouched.
fn undoStale(kept: *const edit.History, current: []const u8) u32 {
    var report: Diag.List = .init(gpa);
    defer report.deinit();
    edit.revision.sayStale(&report, "this undo", kept.after, edit.revision.revision(current)) catch
        return @intFromEnum(Status.oom);
    publishDiags(.operation, &report);
    return @intFromEnum(Status.diagnostics);
}

// ---------------------------------------------------------------------------
// Exports — the exporters
// ---------------------------------------------------------------------------

/// A pacer score at `tpr_outPtr`. `flags` is a bit set over plan 10's
/// switches: bit 0 `--velocity`, bit 1 `--ease linear`, bit 2
/// `--no-hints`, bit 3 `--section-markers`. Everything else keeps
/// `export/score.zig`'s defaults, which are the ones the CLI prints. A
/// document `tpr_loadFile` produced passes its dump's easing hints (plan
/// 04's rule 2, `Dumped.easeHints`), so the score of a file with a stale
/// curve lane is `tempura export-score FILE`'s, header name aside.
///
/// Returns the text's length; 0 when nothing is loaded, the score was
/// refused, or the text is over `tpr_outCap` — the `'TPDG'` blob says
/// which. The one refusal is the CLI's (`cli/export_score.zig`): a
/// conducted document whose file is not here answers every position
/// with plan 03's placeholder, and `(transport :bpm 120)` under a header
/// naming the conductor is a wrong score, not a score with a warning —
/// nothing downstream could tell it from a piece that really is at 120.
/// `tpr_attachAnchor` is the way out in the browser.
export fn tpr_exportScore(flags: u32) u32 {
    const s = live() orelse return notLoaded();
    if (doc.conductedPlaceholder(&s.result.doc)) return refuseScore(s);
    // The dump's easing hints, when this document came out of a file —
    // the CLI's `export-score song.it` passes the same ones.
    var result = exporter.exportScore(
        gpa,
        &s.result.doc,
        &s.derived,
        s.hints(),
        scoreOptions(flags),
    ) catch return outOfMemory("exporting the score");
    defer result.deinit();
    return fillOrSay(&out_buffer, result.text, "score", &result.diags);
}

/// `tpr_exportScore`'s and `tpr_exportScoreMap`'s flags, one spelling:
/// bit 0 `--velocity`, bit 1 `--ease linear`, bit 2 `--no-hints`, bit 3
/// `--section-markers`. Everything else keeps `export/score.zig`'s
/// defaults, which are the ones the CLI prints.
fn scoreOptions(flags: u32) exporter.Options {
    return .{
        .velocity = flags & 1 != 0,
        .ease_linear = flags & 2 != 0,
        .no_hints = flags & 4 != 0,
        .section_markers = flags & 8 != 0,
    };
}

/// `'TPMP'` at `tpr_mapPtr`: the position map of the score
/// `tpr_exportScore(flags)` hands back, because both verbs run the same
/// deterministic export over the same loaded document. Call it with the
/// same flags; the map's text spans index that exact text. Returns the
/// blob's length; 0 when nothing is loaded, the score is refused (the
/// same refusal `tpr_exportScore` spells), or the blob is past `MAP_CAP`,
/// which the `'TPDG'` blob says. Fills ONLY the map zone.
export fn tpr_exportScoreMap(flags: u32) u32 {
    const s = live() orelse return notLoaded();
    if (doc.conductedPlaceholder(&s.result.doc)) return refuseScore(s);

    var result = exporter.exportScore(
        gpa,
        &s.result.doc,
        &s.derived,
        s.hints(),
        scoreOptions(flags),
    ) catch return outOfMemory("exporting the score map");
    defer result.deinit();
    const blob = TprAbi.encodeMap(result.map, &map_buffer) catch {
        const len = TprAbi.mapEncodedLen(result.map);
        return tooBig("position map", len, MAP_CAP, &result.diags);
    };
    publishDiags(.operation, &result.diags);
    return @intCast(blob.len);
}

/// `'TPOR'` at `tpr_mapPtr`: the versioned companion to the position map,
/// written into the SAME zone — so a host asks for it right after the map
/// it companions, and the map is valid only until this call. Call it with
/// the same flags as `tpr_exportScore`/`tpr_exportScoreMap`: both verbs run
/// the same deterministic export, so every span indexes the document those
/// calls read. Returns the blob's length; 0 when nothing is loaded, the
/// score is refused (`refuseScore`), or the blob is past `MAP_CAP`, which
/// the `'TPDG'` blob says. Fills ONLY the map zone; `'TPMP'`'s bytes never
/// read the companion.
export fn tpr_exportScoreOrigins(flags: u32) u32 {
    const s = live() orelse return notLoaded();
    if (doc.conductedPlaceholder(&s.result.doc)) return refuseScore(s);

    var result = exporter.exportScore(
        gpa,
        &s.result.doc,
        &s.derived,
        s.hints(),
        scoreOptions(flags),
    ) catch return outOfMemory("exporting the score origins");
    defer result.deinit();
    const blob = TprAbi.encodeOrigins(&result.origins, &map_buffer) catch {
        const len = TprAbi.originsEncodedLen(&result.origins);
        return tooBig("origins companion", len, MAP_CAP, &result.diags);
    };
    publishDiags(.operation, &result.diags);
    return @intCast(blob.len);
}

/// `tpr_exportScore`'s refusal, said: one `anchor_unavailable` at the
/// conductor's own `(anchor …)`, in the CLI's words, with the browser's
/// way out named beside the CLI's. Stage `.operation`, because this is
/// the CALL's verdict and not the load's — the load said its own
/// `anchor_unavailable` at status 1, and that report is what a host
/// reads again once `tpr_attachAnchor` reloads the document. Before this
/// existed the placeholder score went out AND the exporter's empty list
/// overwrote the load's report: a clean score, as far as a host could
/// tell.
fn refuseScore(s: *const State) u32 {
    const d = &s.result.doc;
    // `conductedPlaceholder` answered true, so the conductor and its
    // anchor are both here; the fallbacks keep a broken invariant a
    // diagnostic rather than a trap.
    const id: []const u8 = d.conductor orelse "";
    const anchor = d.anchorById(id);
    const file: []const u8 = if (anchor) |a| a.file else "";
    const span: Diag.Span = if (anchor) |a| a.span else .{ .start = 0, .end = 0 };

    var report: Diag.List = .init(gpa);
    defer report.deinit();
    report.add(
        .anchor_unavailable,
        .err,
        span,
        "the anchor '{s}' conducts this document and its file ({s}) is not here, so the score's " ++
            "transport would be the placeholder's 120 quarter notes per minute in [4 4] under a " ++
            "header naming the conductor; nothing was written — attach the file " ++
            "(`tpr_attachAnchor`) or inline the tier (`tempura inline`)",
        .{ id, file },
    ) catch return outOfMemory("refusing the score");
    publishDiags(.operation, &report);
    return 0;
}

/// The document as a file at `tpr_outPtr`, residue attached — plan 10's
/// `build` row. `kind` is 0 for `.mid` and 1 for `.it`. Returns the byte
/// count; 0 when nothing is loaded, the kind is unknown, the build was
/// refused (a cross-kind ask), or the bytes are over `tpr_outCap` — the
/// `'TPDG'` blob says which.
///
/// A conducted document whose file is not here still BUILDS here, where
/// `tpr_exportScore` refuses. The CLI's `build` gates on the load's
/// verdict as a whole ("a defective document does not get to produce
/// bytes"); this surface leaves that gate to the host, which had status
/// 1 at load, and the blob carries `missingTier`'s `anchor_unavailable`
/// naming the anchor whose content the bytes lack. A score's one line is
/// a claim about the conductor's time; a fresh file of the document's
/// own lanes claims nothing about a file it does not contain.
export fn tpr_build(kind: u32) u32 {
    const s = live() orelse return notLoaded();
    const anchor_kind = kindOf(kind) orelse
        return say(null, "kind {d} is neither 0 (.mid) nor 1 (.it); nothing was built", .{kind});
    const live_schema = liveSchema() orelse return outOfMemory("loading the schema");

    var built = doc.pipeline.build(
        gpa,
        live_schema,
        s.source,
        &s.result.doc,
        &s.derived,
        anchor_kind,
        .{ .anchor_bytes = s.anchor_bytes },
    ) catch return outOfMemory("building");
    defer built.deinit();
    // A refused build is no bytes and a report that says why; a build
    // the out zone cannot hold says so AND what the build found.
    return fillOrSay(&out_buffer, built.bytes, "file", &built.diags);
}
