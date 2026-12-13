//! The rules plan 02 states over the finished VALUE.
//!
//! `fromSjon.zig` walks the tree and builds a `Doc`; these read the
//! `Doc` and never the tree. The seam is real and not a filing
//! convenience: an anchor's bytes, two notes overlapping, a clip's
//! phrase, a scene's name and a placement's binds are all relations
//! between values that a tree walk happens to be standing next to, and
//! the edit engine will want to ask the same questions of a `Doc` it has
//! changed without a tree in sight. (The split is also what the brief
//! asks for once `fromSjon.zig` passes its size: one responsibility per
//! file.)
//!
//! Every one of them collects rather than aborts, and every diagnostic
//! carries the offending form's span from the value it was read into.

const std = @import("std");

const Diag = @import("../Diag.zig");
const Doc = @import("Value.zig");
const Resolver = @import("Resolver.zig");

const testing = std.testing;

/// Collecting a diagnostic can only fail the way any allocation fails.
pub const Error = error{OutOfMemory};

/// The anchor rules, at the point where its bytes would be honoured
/// (plan 02, "(anchor …)"; the controller's ruling on the two optional
/// keys).
///
/// An INLINE dump's anchor is left alone HERE and verified where its
/// dump is read instead (`fromSjon.Ctx.verifiedAnchorBytes`): an
/// `(it/module …)` keeps each opaque body as a `(bin :at :len)` into the
/// anchor's file, so those bytes are honoured after all and the check
/// belongs beside the offsets it guards, once per dump. A BY-REFERENCE
/// anchor is read only when the host handed the bridge a resolver:
/// without one nothing was asked of anybody, and the anchor is recorded
/// unresolved in silence.
///
/// Sets `anchor.resolved` on success. Either way the anchor stays in
/// the document: it is recorded, and what could not be verified is said
/// with a span rather than dropped.
pub fn anchorBytes(
    diags: *Diag.List,
    anchor: *Doc.Anchor,
    resolver: ?Resolver.Resolver,
) Error!void {
    if (anchor.inline_dump) return;
    const r = resolver orelse return;
    const span = anchor.span;

    const bytes = r.read(anchor.file) orelse {
        try diags.add(
            .anchor_unavailable,
            .err,
            span,
            "no resolver could read \"{s}\"; the anchor is recorded unresolved",
            .{anchor.file},
        );
        return;
    };
    // The manifest made `:size` and `:sha256` optional; the host does
    // not. Bytes honoured without both cannot be verified, and an
    // unverifiable read is the same refusal as a failed one — never a
    // silent re-read.
    const size = anchor.size orelse {
        try diags.add(
            .anchor_mismatch,
            .err,
            span,
            "\"{s}\" was read, and this anchor declares no :size to check it against",
            .{anchor.file},
        );
        return;
    };
    const digest = anchor.sha256 orelse {
        try diags.add(
            .anchor_mismatch,
            .err,
            span,
            "\"{s}\" was read, and this anchor declares no readable :sha256 to check it against",
            .{anchor.file},
        );
        return;
    };
    if (!Resolver.verify(bytes, size, digest)) {
        try diags.add(
            .anchor_mismatch,
            .err,
            span,
            "\"{s}\" is {d} bytes and does not match the declared :size {d} / :sha256",
            .{ anchor.file, bytes.len, size },
        );
        return;
    }
    anchor.resolved = true;
}

/// Two notes on one key overlapping in one lane (plan 02,
/// `note_overlap`; the midi set's `note_overlaps_self`).
///
/// A note with no duration sounds over an empty window and overlaps
/// nothing, which is what `[at, at + dur)` says. O(n²) over one lane's
/// notes, which is the honest shape: the pairs are what the rule is
/// about, and a lane's note count is a document's, not a file's.
pub fn noteOverlap(diags: *Diag.List, lane: *const Doc.Lane) Error!void {
    for (lane.notes, 0..) |a, i| {
        if (a.dur <= 0) continue;
        for (lane.notes[i + 1 ..]) |b| {
            if (b.dur <= 0 or b.key != a.key) continue;
            if (b.at < a.at +| a.dur and a.at < b.at +| b.dur) {
                try diags.add(
                    .note_overlap,
                    .err,
                    b.span,
                    "lane {s} already sounds key {d} at tick {d}",
                    .{ lane.name, a.key, b.at },
                );
            }
        }
    }
}

/// A clip places the phrase's lane of the same `:name` as the placing
/// lane; a phrase with no such lane places nothing (plan 02,
/// `clip_lane_missing`). That the phrase EXISTS is SJON's cross-ref and
/// not this. Where a clip's window ends is `fromSjon.contentEnd`'s
/// question, through `Doc.Clip.window`, and not this check's.
pub fn clipPlacement(diags: *Diag.List, doc: *const Doc.Doc) Error!void {
    for (doc.lanes) |lane| {
        for (lane.clips) |clip| {
            const phrase = doc.phraseByName(clip.phrase) orelse continue;

            var found = false;
            for (phrase.lanes) |pl| {
                if (std.mem.eql(u8, pl.name, lane.name)) found = true;
            }
            if (!found) try diags.add(
                .clip_lane_missing,
                .err,
                clip.span,
                "phrase {s} has no lane named {s}, so this clip places nothing",
                .{ clip.phrase, lane.name },
            );
        }
    }
}

/// A section exports to a pacer `(scene …)` of the same name (plan 02,
/// plan 08), so a pass-through scene under a section's name is the same
/// collision, `scene_duplicate`.
///
/// Two SECTIONS of one name are not asked here any more: a section's
/// `:name` is a cross-ref target now (a relation names it), so the
/// manifest refuses the second one itself, as `duplicate_cross_ref_target`
/// — and said twice, a reader would fix one and be told the other. The
/// first one declared is the landmark every relation resolves to.
pub fn sceneNames(diags: *Diag.List, doc: *const Doc.Doc) Error!void {
    for (doc.passthrough) |p| {
        if (!std.mem.eql(u8, p.head, "scene")) continue;
        const name = sceneName(p.text) orelse continue;
        for (doc.sections) |s| {
            if (std.mem.eql(u8, s.name, name)) try diags.add(
                .scene_duplicate,
                .err,
                p.span,
                "a (section :name {s} …) already exports to a scene of that name",
                .{name},
            );
        }
    }
}

/// Two `(lane …)` forms sharing a `:name` (plan 02, "(lane …)":
/// "`:name` symbol, unique across the timeline's lanes").
///
/// The name is what a `(clip …)` matches a phrase's lane by and what
/// `:target` defaults to, so a second one makes both ambiguous. Reported
/// at the SECOND lane's span — the first is the one that was already
/// there. A phrase's lanes are a different namespace (one per placing
/// lane name) and are not checked against these.
pub fn laneNames(diags: *Diag.List, doc: *const Doc.Doc) Error!void {
    for (doc.lanes, 0..) |lane, i| {
        for (doc.lanes[i + 1 ..]) |other| {
            if (std.mem.eql(u8, lane.name, other.name)) try diags.add(
                .lane_duplicate,
                .err,
                other.span,
                "a lane named {s} is already declared; a lane's name is unique across the " ++
                    "timeline's lanes",
                .{other.name},
            );
        }
    }
}

/// Which `:output` members the mirrored pacer manifest advertises — the
/// answer `Schema.pacer_trigger_outputs` derives from its text at compile
/// time. A parameter rather than a constant so a test can hand the checks
/// a runtime that does not know `age`.
pub const EventOutputs = struct {
    packet: bool = true,
    age: bool = false,

    /// Whether this runtime writes `output`.
    fn has(self: EventOutputs, output: Doc.EventOutput) bool {
        return switch (output) {
            .packet => self.packet,
            .age => self.age,
        };
    }
};

/// The rules a `(place …)` states over one phrase, per placement (Tide
/// slice 3). They read the finished document and never the tree: which
/// lanes a phrase has, which kind each is, which target each writes, and
/// which writers fight.
///
/// The severity the table asks for — every one an error — and the span:
/// a bind's own form for a bad bind, the `:output` / `:idle` VALUE for a
/// bad value, and the placement for a phrase lane nothing binds. The
/// passes run in the table's order so a document with several faults
/// reports them in one stable order.
pub fn placeBindings(
    diags: *Diag.List,
    doc: *const Doc.Doc,
    outputs: EventOutputs,
) Error!void {
    for (doc.places) |place| {
        try bindLaneMissing(diags, doc, place);
    }
    for (doc.places) |place| {
        try bindLaneCounts(diags, doc, place);
    }
    for (doc.places) |place| {
        try bindLaneKinds(diags, doc, place);
    }
    for (doc.places) |place| {
        try bindOutputs(diags, doc, place);
    }
    for (doc.places) |place| {
        try bindArities(diags, doc, place);
    }
    for (doc.places) |place| {
        try bindOutputSupport(diags, doc, place, outputs);
    }
    try writerConflicts(diags, doc);
}

fn bindLaneMissing(diags: *Diag.List, doc: *const Doc.Doc, place: Doc.Place) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    for (place.binds) |bind| {
        if (laneNamed(phrase, bind.lane) != null) continue;
        try diags.add(
            .bind_lane_missing,
            .err,
            bind.span,
            "phrase {s} has no lane named {s}, so this bind places nothing",
            .{ place.phrase, bind.lane },
        );
    }
}

fn bindLaneCounts(diags: *Diag.List, doc: *const Doc.Doc, place: Doc.Place) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    // Every lane of a placed phrase is bound — and, further down, to any
    // one target only once.
    for (phrase.lanes) |lane| {
        var seen = false;
        for (place.binds) |bind| {
            if (std.mem.eql(u8, bind.lane, lane.name)) seen = true;
        }
        if (seen) continue;
        try diags.add(
            .bind_lane_count,
            .err,
            place.span,
            "phrase {s} has a lane {s} that this placement does not bind; every lane of a " ++
                "placed phrase is bound",
            .{ place.phrase, lane.name },
        );
    }
    // One lane may drive several DIFFERENT targets; the same pair twice
    // is a repeat, reported at the second bind.
    for (place.binds, 0..) |bind, i| {
        for (place.binds[0..i]) |earlier| {
            if (!std.mem.eql(u8, earlier.lane, bind.lane)) continue;
            if (!std.mem.eql(u8, earlier.target, bind.target)) continue;
            try diags.add(
                .bind_lane_count,
                .err,
                bind.span,
                "lane {s} is bound to {s} twice by this placement; one lane writes one target " ++
                    "once",
                .{ bind.lane, bind.target },
            );
        }
    }
}

fn bindLaneKinds(diags: *Diag.List, doc: *const Doc.Doc, place: Doc.Place) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    for (place.binds) |bind| {
        const lane = laneNamed(phrase, bind.lane) orelse continue;
        if (lane.kind != .query and lane.kind != .formula) continue;
        try diags.add(
            .bind_lane_kind,
            .err,
            bind.span,
            "phrase lane {s} is a computed {t} lane, and a placement places lanes with " ++
                "content, never a computed one",
            .{ bind.lane, lane.kind },
        );
    }
}

fn bindOutputs(diags: *Diag.List, doc: *const Doc.Doc, place: Doc.Place) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    for (place.binds) |bind| {
        const lane = laneNamed(phrase, bind.lane) orelse continue;
        if (lane.kind != .events) {
            // `:output` and `:idle` are an events lane's, and only its.
            if (bind.output != null) try diags.add(
                .bind_output_invalid,
                .err,
                bind.output_span,
                "the bind of lane {s} places a {t} lane, and only an events lane's bind " ++
                    "carries :output",
                .{ bind.lane, lane.kind },
            );
            if (bind.idle != null) try diags.add(
                .bind_output_invalid,
                .err,
                bind.idle_span,
                "the bind of lane {s} places a {t} lane, and only an events lane's bind " ++
                    "carries :idle",
                .{ bind.lane, lane.kind },
            );
            continue;
        }
        if (bind.output == null) try diags.add(
            .bind_output_invalid,
            .err,
            bind.span,
            "the bind of lane {s} names no :output; an events lane writes a trigger, whose " ++
                "output is packet or age",
            .{bind.lane},
        );
        if (bind.idle == null) try diags.add(
            .bind_output_invalid,
            .err,
            bind.span,
            "the bind of lane {s} names no :idle; the target holds this value before the first " ++
                "event",
            .{bind.lane},
        );
        if (bind.output) |output| {
            if (output == .age) {
                if (bind.idle) |idle| {
                    if (idle.ncomp != 1) try diags.add(
                        .bind_output_invalid,
                        .err,
                        bind.idle_span,
                        "an age output writes one lane, so its :idle is one number; this one " ++
                            "has {d} components",
                        .{idle.ncomp},
                    );
                }
            }
        }
    }
}

fn bindArities(diags: *Diag.List, doc: *const Doc.Doc, place: Doc.Place) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    for (place.binds) |bind| {
        const lane = laneNamed(phrase, bind.lane) orelse continue;
        if (lane.kind != .events) continue;
        const output = bind.output orelse continue;
        const idle = bind.idle orelse continue;
        const declared = declaredArity(doc, bind.target);
        switch (output) {
            .age => if (declared) |arity| {
                if (arity == 1) continue;
                try diags.add(
                    .bind_arity_mismatch,
                    .err,
                    bind.idle_span,
                    "the target {s} declares arity {d}, and an age output needs a scalar target",
                    .{ bind.target, arity },
                );
            },
            .packet => {
                const want: u8 = declared orelse 4;
                if (idle.ncomp == want) continue;
                if (declared != null) {
                    try diags.add(
                        .bind_arity_mismatch,
                        .err,
                        bind.idle_span,
                        "the target {s} declares arity {d}, and this :idle has {d} components",
                        .{ bind.target, want, idle.ncomp },
                    );
                } else {
                    try diags.add(
                        .bind_arity_mismatch,
                        .err,
                        bind.idle_span,
                        "the document does not declare the target {s}, so its :idle must have " ++
                            "four components; this one has {d}",
                        .{ bind.target, idle.ncomp },
                    );
                }
            },
        }
    }
}

fn bindOutputSupport(
    diags: *Diag.List,
    doc: *const Doc.Doc,
    place: Doc.Place,
    outputs: EventOutputs,
) Error!void {
    const phrase = doc.phraseByName(place.phrase) orelse return;
    for (place.binds) |bind| {
        const lane = laneNamed(phrase, bind.lane) orelse continue;
        if (lane.kind != .events) continue;
        const output = bind.output orelse continue;
        if (outputs.has(output)) continue;
        try diags.add(
            .event_output_unsupported,
            .err,
            bind.output_span,
            "the mirrored pacer manifest does not advertise :output {t}, so a runtime built " ++
                "from it would refuse this score",
            .{output},
        );
    }
}

/// The writers that would fight over one target. Curve binds are collected
/// across every placement (a later curve write wins each tick); a TRIGGER
/// writer — an events bind, a notes bind, or a notes lane's exported
/// `(trigger …)` — is refused when an earlier one already claims that
/// target. Legacy writers stay untouched: two native lanes on one target
/// are legal and ordered by text.
fn writerConflicts(diags: *Diag.List, doc: *const Doc.Doc) Error!void {
    const arena = diags.arena.allocator();
    // The first writer of each target, by kind. The lists live in the
    // report's arena: a conflict's message is formatted into the same
    // place, and the bookkeeping dies with the report.
    var curve_targets: std.ArrayList(Writer) = .empty;
    defer curve_targets.deinit(arena);
    var event_targets: std.ArrayList(Writer) = .empty;
    defer event_targets.deinit(arena);

    for (doc.places) |place| {
        const phrase = doc.phraseByName(place.phrase) orelse continue;
        for (place.binds) |bind| {
            const lane = laneNamed(phrase, bind.lane) orelse continue;
            switch (lane.kind) {
                .events, .notes => try claimTrigger(
                    diags,
                    &event_targets,
                    doc,
                    bind,
                    lane.kind,
                    arena,
                ),
                .curve => try claimCurve(diags, &curve_targets, bind, arena),
                .query, .formula => {},
            }
        }
    }
}

/// Claim one bind's target as a trigger writer: an events bind and a
/// notes bind both export a `(trigger …)`, so both are refused when an
/// earlier bind or a notes lane already writes it.
fn claimTrigger(
    diags: *Diag.List,
    claimed: *std.ArrayList(Writer),
    doc: *const Doc.Doc,
    bind: Doc.Bind,
    kind: Doc.LaneKind,
    arena: std.mem.Allocator,
) Error!void {
    if (firstWriter(claimed.items, bind.target)) |first| {
        // The events spelling is the one the existing corpus pins; a
        // notes bind says what it is.
        const second = if (kind == .events)
            "a second event bind would fight it"
        else
            "a second notes bind would fight it";
        try diags.add(
            .place_writer_conflict,
            .err,
            bind.span,
            "target {s} already has a trigger from the bind of lane {s}; {s}, and the later " ++
                "write wins",
            .{ bind.target, first.lane, second },
        );
        return;
    }
    if (notesWriter(doc, bind.target)) |first| {
        const second = if (kind == .events)
            "a second event bind would fight it"
        else
            "a second notes bind would fight it";
        const which: []const u8 = if (first.bound) "bound" else "native";
        try diags.add(
            .place_writer_conflict,
            .err,
            bind.span,
            "target {s} already has a trigger from the {s} notes lane {s}; {s}, and the " ++
                "later write wins",
            .{ bind.target, which, first.name, second },
        );
        return;
    }
    try claimed.append(arena, .{ .target = bind.target, .lane = bind.lane });
}

/// Claim one curve bind's target: two curve writers on one target fight,
/// and the later write wins.
fn claimCurve(
    diags: *Diag.List,
    claimed: *std.ArrayList(Writer),
    bind: Doc.Bind,
    arena: std.mem.Allocator,
) Error!void {
    if (firstWriter(claimed.items, bind.target)) |first| {
        try diags.add(
            .place_writer_conflict,
            .err,
            bind.span,
            "target {s} already has a curve writer from the bind of lane {s}; two curve " ++
                "writers on one target fight, and the later write wins",
            .{ bind.target, first.lane },
        );
        return;
    }
    try claimed.append(arena, .{ .target = bind.target, .lane = bind.lane });
}

/// A target already claimed, and the phrase lane that claimed it.
const Writer = struct { target: []const u8, lane: []const u8 };

fn firstWriter(writers: []const Writer, target: []const u8) ?Writer {
    for (writers) |w| {
        if (std.mem.eql(u8, w.target, target)) return w;
    }
    return null;
}

/// The notes lane that writes `target`, when one does — a native lane's
/// onsets or a BOUND lane's anchor notes both export as a trigger, so a
/// bind that would add a second trigger there is a conflict either way.
fn notesWriter(doc: *const Doc.Doc, target: []const u8) ?struct {
    name: []const u8,
    bound: bool,
} {
    for (doc.lanes) |lane| {
        if (lane.kind != .notes) continue;
        if (std.mem.eql(u8, lane.target, target)) return .{
            .name = lane.name,
            .bound = lane.binding != null,
        };
    }
    return null;
}

fn laneNamed(phrase: *const Doc.Phrase, name: []const u8) ?Doc.Lane {
    for (phrase.lanes) |lane| {
        if (std.mem.eql(u8, lane.name, name)) return lane;
    }
    return null;
}

/// The arity a `(target :name … :arity …)` pass-through declares for
/// `target`, or null when the document declares none. The text is pacer's
/// and validated against the manifest already; this reads the two tokens
/// the rule compares, as `sceneName` reads a scene's name.
fn declaredArity(doc: *const Doc.Doc, target: []const u8) ?u8 {
    for (doc.passthrough) |p| {
        if (!std.mem.eql(u8, p.head, "target")) continue;
        const decl = targetDeclaration(p.text) orelse continue;
        if (std.mem.eql(u8, decl.name, target)) return decl.arity;
    }
    return null;
}

const TargetDeclaration = struct { name: []const u8, arity: ?u8 };

/// `:name` and `:arity` out of a pass-through `(target …)`'s text.
fn targetDeclaration(src: []const u8) ?TargetDeclaration {
    var name: ?[]const u8 = null;
    var arity: ?u8 = null;
    var i: usize = 0;
    while (nextToken(src, &i)) |tok| {
        if (std.mem.eql(u8, tok, ":name")) {
            const value = nextToken(src, &i) orelse return null;
            name = unquote(value);
        } else if (std.mem.eql(u8, tok, ":arity")) {
            const value = nextToken(src, &i) orelse return null;
            arity = std.fmt.parseInt(u8, value, 10) catch null;
        }
    }
    const got = name orelse return null;
    return .{ .name = got, .arity = arity };
}

/// The next whitespace/`(`/`)`-delimited token in `src`, skipping `;`
/// comments. Strings come back with their quotes; `unquote` peels them.
fn nextToken(src: []const u8, i: *usize) ?[]const u8 {
    while (i.* < src.len) {
        const c = src[i.*];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '(' or c == ')') {
            i.* += 1;
        } else if (c == ';') {
            while (i.* < src.len and src[i.*] != '\n') i.* += 1;
        } else break;
    }
    if (i.* >= src.len) return null;
    const start = i.*;
    if (src[start] == '"') {
        i.* += 1;
        while (i.* < src.len) : (i.* += 1) {
            if (src[i.*] == '\\') {
                i.* += 1;
                continue;
            }
            if (src[i.*] == '"') {
                i.* += 1;
                break;
            }
        }
        return src[start..@min(i.*, src.len)];
    }
    while (i.* < src.len) : (i.* += 1) {
        switch (src[i.*]) {
            ' ', '\t', '\r', '\n', ';', '(', ')', '"' => break,
            else => {},
        }
    }
    return src[start..i.*];
}

fn unquote(tok: []const u8) []const u8 {
    if (tok.len >= 2 and tok[0] == '"' and tok[tok.len - 1] == '"') return tok[1 .. tok.len - 1];
    return tok;
}

/// The `:name` of a pass-through `(scene …)`, read out of its source
/// text.
///
/// A scene is pacer's form and tempura never parses one — it keeps the
/// text and hands it back (plan 02: "tempura never derives from them and
/// never edits them"). This reads the one token the rule has to compare
/// and answers null when the text spells none, which is a name that
/// cannot collide rather than a guess.
///
/// A QUOTED name is unquoted: pacer types a scene's `:name` as a string
/// (`schema/pacer.sjon`), so `(scene :name "intro" …)` and
/// `(section :name intro …)` are the same name and must collide. The
/// unquoting is textual and deliberately shallow — an escape inside a
/// scene name would not compare equal, which fails towards NOT reporting
/// a collision rather than towards inventing one.
///
/// `pub` because the exporter asks the same question of a document the
/// bridge may never have seen (`export/score.zig`): one reader, not two.
/// The answer borrows `src`.
pub fn sceneName(src: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, src, ":name") orelse return null;
    var i = at + ":name".len;
    while (i < src.len and (src[i] == ' ' or src[i] == '\t')) i += 1;
    if (i < src.len and src[i] == '"') {
        const start = i + 1;
        const close = std.mem.indexOfScalarPos(u8, src, start, '"') orelse return null;
        return if (close > start) src[start..close] else null;
    }
    const start = i;
    while (i < src.len and !std.ascii.isWhitespace(src[i]) and src[i] != ')') i += 1;
    return if (i > start) src[start..i] else null;
}

// ---------------------------------------------------------------------
// Tests
//
// The end-to-end tests for every code below live in `fromSjon.zig`, on
// whole documents — that is where the span and the message are worth
// asserting on. These are the unit tests for the parts a document
// cannot easily reach: the arithmetic and the text scan.
// ---------------------------------------------------------------------

fn lanesOf(notes: []Doc.Note) Doc.Lane {
    return .{
        .name = "flash",
        .kind = .notes,
        .target = "flash",
        .range = null,
        .binding = null,
        .notes = notes,
        .keyframes = &.{},
        .clips = &.{},
        .query_src = null,
        .expr_src = null,
        .span = .{ .start = 0, .end = 1 },
    };
}

fn note(at: i64, dur: i64, key: u7) Doc.Note {
    return .{
        .at = at,
        .dur = dur,
        .key = key,
        .vel = 100,
        .ch = 0,
        .off_vel = null,
        .span = .{ .start = @intCast(at), .end = @intCast(at + 1) },
    };
}

test "checks.noteOverlap: the half-open window, one key at a time" {
    var diags: Diag.List = .init(testing.allocator);
    defer diags.deinit();

    // Touching is not overlapping: `[0, 4)` then `[4, 8)`.
    var touching = [_]Doc.Note{ note(0, 4, 36), note(4, 4, 36) };
    var lane = lanesOf(&touching);
    try noteOverlap(&diags, &lane);
    try testing.expectEqual(@as(usize, 0), diags.count(.note_overlap));

    // Different keys never collide, however deep they sit in each other.
    var keys = [_]Doc.Note{ note(0, 8, 36), note(1, 8, 38) };
    lane = lanesOf(&keys);
    try noteOverlap(&diags, &lane);
    try testing.expectEqual(@as(usize, 0), diags.count(.note_overlap));

    // A zero-length note sounds over nothing.
    var empty = [_]Doc.Note{ note(0, 0, 36), note(0, 4, 36) };
    lane = lanesOf(&empty);
    try noteOverlap(&diags, &lane);
    try testing.expectEqual(@as(usize, 0), diags.count(.note_overlap));

    // And the real thing, reported at the SECOND note's span.
    var over = [_]Doc.Note{ note(0, 8, 36), note(4, 8, 36) };
    lane = lanesOf(&over);
    try noteOverlap(&diags, &lane);
    try testing.expectEqual(@as(usize, 1), diags.count(.note_overlap));
    try testing.expectEqual(@as(u32, 4), diags.items()[0].span.start);
}

test "checks.sceneName: the one token the scene rule compares" {
    try testing.expectEqualStrings("intro", sceneName("(scene :name intro :at 0b :dur 4b)").?);
    try testing.expectEqualStrings("intro", sceneName("(scene :at 0b :name intro)").?);
    try testing.expectEqualStrings("intro", sceneName("(scene :name intro)").?);
    // No name, or nothing after it: a scene that cannot collide.
    try testing.expect(sceneName("(scene :at 0b :dur 4b)") == null);
    try testing.expect(sceneName("(scene :name )") == null);
}

test "checks.clipPlacement: a phrase with no lane of the placing lane's name is clip_lane_missing" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    var phrase_lanes = [_]Doc.Lane{lanesOf(&.{})};
    var phrases = [_]Doc.Phrase{.{
        .name = "fill",
        .length = 100,
        .lanes = &phrase_lanes,
        .span = .{ .start = 0, .end = 1 },
    }};
    var clips = [_]Doc.Clip{.{
        .at = 1000,
        .phrase = "fill",
        .repeat = 3,
        .offset = 20,
        .length = null,
        .transpose = 0,
        .span = .{ .start = 0, .end = 1 },
    }};
    var lanes = [_]Doc.Lane{lanesOf(&.{})};
    lanes[0].clips = &clips;
    doc.phrases = &phrases;
    doc.lanes = &lanes;

    try clipPlacement(&diags, &doc);
    try testing.expectEqual(@as(usize, 0), diags.count(.clip_lane_missing));

    // A phrase with no lane of the placing lane's name places nothing.
    phrase_lanes[0].name = "glow";
    try clipPlacement(&diags, &doc);
    try testing.expectEqual(@as(usize, 1), diags.count(.clip_lane_missing));
}

test "checks.sceneName: a quoted name is the same name" {
    // pacer types a scene's `:name` as a string, so the two spellings of
    // one name have to collide.
    try testing.expectEqualStrings("intro", sceneName("(scene :name \"intro\" :at 0b :dur 4b)").?);
    try testing.expectEqualStrings("bar 41", sceneName("(scene :name \"bar 41\")").?);
    try testing.expect(sceneName("(scene :name \"\")") == null);
    try testing.expect(sceneName("(scene :name \"unterminated)") == null);
}

test "checks.targetDeclaration: :name and :arity out of a pacer (target …)" {
    const full = targetDeclaration("(target :name jumpPacket :arity 4)").?;
    try testing.expectEqualStrings("jumpPacket", full.name);
    try testing.expectEqual(@as(u8, 4), full.arity.?);

    // A quoted name is the same name; an absent :arity is no arity.
    const quoted = targetDeclaration("(target :name \"jumpAge\")").?;
    try testing.expectEqualStrings("jumpAge", quoted.name);
    try testing.expect(quoted.arity == null);

    // Comments are layout, and a form with no name declares nothing.
    const commented = targetDeclaration("(target :arity 1 ; one number\n :name x)").?;
    try testing.expectEqualStrings("x", commented.name);
    try testing.expectEqual(@as(u8, 1), commented.arity.?);
    try testing.expect(targetDeclaration("(target :arity 4)") == null);
}

/// An `events` lane with one point, for the hand-built documents below.
/// The event slice lives in a static const this borrows.
fn eventsLane(name: []const u8) Doc.Lane {
    const points = struct {
        const one = [_]Doc.Event{.{ .at = 0, .span = .{ .start = 0, .end = 1 } }};
    };
    return .{
        .name = name,
        .kind = .events,
        .target = name,
        .range = null,
        .binding = null,
        .notes = &.{},
        .keyframes = &.{},
        .clips = &.{},
        .events = @constCast(&points.one),
        .query_src = null,
        .expr_src = null,
        .span = .{ .start = 0, .end = 1 },
    };
}

/// One bind at `span`'s own bytes. Byte offsets here are arbitrary: a
/// hand-built value's spans are compared, never sliced.
fn bindAt(lane: []const u8, target: []const u8, span: Diag.Span) Doc.Bind {
    return .{ .lane = lane, .target = target, .span = span };
}

test "checks.placeBindings: a runtime without age refuses :output age, and names the value" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    var phrase_lanes = [_]Doc.Lane{eventsLane("launch")};
    var phrases = [_]Doc.Phrase{.{
        .name = "jump",
        .length = 100,
        .lanes = &phrase_lanes,
        .span = .{ .start = 0, .end = 1 },
    }};
    var binds = [_]Doc.Bind{.{
        .lane = "launch",
        .target = "jumpAge",
        .output = .age,
        .idle = .{ .value = .{ -1, 0, 0, 0 }, .ncomp = 1 },
        .span = .{ .start = 10, .end = 80 },
        .output_span = .{ .start = 60, .end = 63 },
        .idle_span = .{ .start = 72, .end = 74 },
    }};
    var places = [_]Doc.Place{.{
        .phrase = "jump",
        .at = 0,
        .repeat = 1,
        .binds = &binds,
        .lane_offset = 0,
        .span = .{ .start = 10, .end = 80 },
    }};
    doc.phrases = &phrases;
    doc.places = &places;

    // A 0.2.0 runtime: `age` is not one of its outputs.
    try placeBindings(&diags, &doc, .{ .packet = true, .age = false });
    try testing.expectEqual(@as(usize, 1), diags.count(.event_output_unsupported));
    const d = diags.items()[0];
    try testing.expectEqual(Diag.Span{ .start = 60, .end = 63 }, d.span);
    try testing.expectEqual(Diag.Severity.err, d.severity);
    try testing.expectEqualStrings(
        "the mirrored pacer manifest does not advertise :output age, so a runtime built from it " ++
            "would refuse this score",
        d.message,
    );

    // The 0.3.0 mirror both hosts embed: nothing to say.
    var supported: Diag.List = .init(gpa);
    defer supported.deinit();
    try placeBindings(&supported, &doc, .{ .packet = true, .age = true });
    try testing.expectEqual(@as(usize, 0), supported.items().len);
}

test "checks.placeBindings: missing lanes, unbound lanes and two curve writers" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    // A phrase with two curve lanes; the first placement binds one lane
    // and a name the phrase does not have, the second binds the same
    // target the first wrote.
    var phrase_lanes = [_]Doc.Lane{ lanesOf(&.{}), lanesOf(&.{}) };
    phrase_lanes[0].name = "a";
    phrase_lanes[0].kind = .curve;
    phrase_lanes[1].name = "b";
    phrase_lanes[1].kind = .curve;
    var phrases = [_]Doc.Phrase{.{
        .name = "jump",
        .length = 100,
        .lanes = &phrase_lanes,
        .span = .{ .start = 0, .end = 1 },
    }};
    var first_binds = [_]Doc.Bind{
        bindAt("a", "zoom", .{ .start = 100, .end = 120 }),
        bindAt("ghost", "fade", .{ .start = 130, .end = 150 }),
    };
    var second_binds = [_]Doc.Bind{
        bindAt("a", "zoom", .{ .start = 300, .end = 320 }),
        bindAt("b", "calm", .{ .start = 330, .end = 350 }),
    };
    var places = [_]Doc.Place{
        .{
            .phrase = "jump",
            .at = 0,
            .repeat = 1,
            .binds = &first_binds,
            .lane_offset = 0,
            .span = .{ .start = 50, .end = 160 },
        },
        .{
            .phrase = "jump",
            .at = 200,
            .repeat = 1,
            .binds = &second_binds,
            .lane_offset = 0,
            .span = .{ .start = 250, .end = 360 },
        },
    };
    doc.phrases = &phrases;
    doc.places = &places;

    try placeBindings(&diags, &doc, .{ .packet = true, .age = true });
    try testing.expectEqual(@as(usize, 1), diags.count(.bind_lane_missing));
    try testing.expectEqual(@as(usize, 1), diags.count(.bind_lane_count));
    try testing.expectEqual(@as(usize, 1), diags.count(.place_writer_conflict));

    // The missing lane is the first bind's span; the unbound lane is the
    // first placement's own span; the conflict names the later bind.
    try testing.expectEqual(Diag.Span{ .start = 130, .end = 150 }, diags.items()[0].span);
    try testing.expectEqual(Diag.Span{ .start = 50, .end = 160 }, diags.items()[1].span);
    var conflicts: usize = 0;
    for (diags.items()) |d| {
        if (d.code != .place_writer_conflict) continue;
        conflicts += 1;
        try testing.expectEqual(Diag.Span{ .start = 300, .end = 320 }, d.span);
    }
    try testing.expectEqual(@as(usize, 1), conflicts);
}

test "checks.placeBindings: a notes bind claims its target as an events bind does" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    var phrase_lanes = [_]Doc.Lane{ eventsLane("launch"), lanesOf(&.{}) };
    phrase_lanes[1].name = "hit";
    var phrases = [_]Doc.Phrase{.{
        .name = "jump",
        .length = 100,
        .lanes = &phrase_lanes,
        .span = .{ .start = 0, .end = 1 },
    }};
    var binds = [_]Doc.Bind{
        .{
            .lane = "launch",
            .target = "jumpPacket",
            .output = .packet,
            .idle = .{ .value = .{ 0, -1, 0, -1 }, .ncomp = 4 },
            .span = .{ .start = 10, .end = 20 },
        },
        bindAt("hit", "jumpPacket", .{ .start = 30, .end = 40 }),
    };
    var places = [_]Doc.Place{.{
        .phrase = "jump",
        .at = 0,
        .repeat = 1,
        .binds = &binds,
        .lane_offset = 0,
        .span = .{ .start = 10, .end = 40 },
    }};
    doc.phrases = &phrases;
    doc.places = &places;

    try placeBindings(&diags, &doc, .{ .packet = true, .age = true });
    try testing.expectEqual(@as(usize, 1), diags.count(.place_writer_conflict));
    const d = diags.items()[0];
    try testing.expectEqual(Diag.Span{ .start = 30, .end = 40 }, d.span);
    try testing.expectEqualStrings(
        "target jumpPacket already has a trigger from the bind of lane launch; a second " ++
            "notes bind would fight it, and the later write wins",
        d.message,
    );
}

test "checks.placeBindings: a bound or native notes lane is a trigger writer" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();
    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    var lanes = [_]Doc.Lane{ lanesOf(&.{}), lanesOf(&.{}) };
    lanes[0].name = "tape";
    lanes[0].target = "boundHit";
    lanes[0].binding = .{ .anchor = "song", .address = .{ .smf = .{
        .track = 1,
        .ch = .single(0),
        .key = null,
        .curve = null,
    } } };
    lanes[1].name = "kick";
    lanes[1].target = "nativeHit";
    doc.lanes = &lanes;

    var phrase_lanes = [_]Doc.Lane{eventsLane("launch")};
    var phrases = [_]Doc.Phrase{.{
        .name = "jump",
        .length = 100,
        .lanes = &phrase_lanes,
        .span = .{ .start = 0, .end = 1 },
    }};
    var binds = [_]Doc.Bind{
        .{
            .lane = "launch",
            .target = "boundHit",
            .output = .packet,
            .idle = .{ .value = .{ 0, -1, 0, -1 }, .ncomp = 4 },
            .span = .{ .start = 10, .end = 20 },
        },
        .{
            .lane = "launch",
            .target = "nativeHit",
            .output = .packet,
            .idle = .{ .value = .{ 0, -1, 0, -1 }, .ncomp = 4 },
            .span = .{ .start = 30, .end = 40 },
        },
    };
    var places = [_]Doc.Place{.{
        .phrase = "jump",
        .at = 0,
        .repeat = 1,
        .binds = &binds,
        .lane_offset = 0,
        .span = .{ .start = 10, .end = 40 },
    }};
    doc.phrases = &phrases;
    doc.places = &places;

    try placeBindings(&diags, &doc, .{ .packet = true, .age = true });
    try testing.expectEqual(@as(usize, 2), diags.count(.place_writer_conflict));
    try testing.expectEqualStrings(
        "target boundHit already has a trigger from the bound notes lane tape; a second event " ++
            "bind would fight it, and the later write wins",
        diags.items()[0].message,
    );
    try testing.expectEqualStrings(
        "target nativeHit already has a trigger from the native notes lane kick; a second " ++
            "event bind would fight it, and the later write wins",
        diags.items()[1].message,
    );
}

test "checks.laneNames: the second lane of a name is lane_duplicate" {
    const gpa = testing.allocator;
    var diags: Diag.List = .init(gpa);
    defer diags.deinit();

    var doc: Doc.Doc = .empty(gpa);
    defer doc.deinit();

    var lanes = [_]Doc.Lane{ lanesOf(&.{}), lanesOf(&.{}), lanesOf(&.{}) };
    lanes[0].name = "flash";
    lanes[1].name = "glow";
    lanes[2].name = "flash";
    lanes[2].span = .{ .start = 77, .end = 99 };
    doc.lanes = &lanes;

    try laneNames(&diags, &doc);
    try testing.expectEqual(@as(usize, 1), diags.count(.lane_duplicate));
    // Reported at the SECOND one: the first is the lane that was there.
    try testing.expectEqual(@as(u32, 77), diags.items()[0].span.start);

    lanes[2].name = "pulse";
    var clean: Diag.List = .init(gpa);
    defer clean.deinit();
    try laneNames(&clean, &doc);
    try testing.expectEqual(@as(usize, 0), clean.count(.lane_duplicate));
}
