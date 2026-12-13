//! `Doc` → the canonical `(timeline …)` text.
//!
//! One document, one spelling. The printer is what makes a dump
//! comparable, a corpus pinnable and an edit reviewable: the same value
//! prints to the same bytes on every host (plan 01's determinism rule),
//! and what it prints reads back as the same value (plan 02, phase 3).
//!
//! The order is plan 02's own reading order: the header, the files the
//! document is arranged around, the map that gives it time, the windows
//! and the points, the lanes, the phrases they place, and last the pacer
//! roots that pass through `export-score` untouched — verbatim, because
//! tempura never derives from one and never edits one.
//!
//! **Positions go through `map.spell`**, which is plan 03's frozen rule:
//! `Nbar` on a bar line, else `Nq` when the tick has an exact short
//! decimal in quarters, else `Nt`. Quantised material reads as music and
//! triplets read as ticks. In a document that WROTE an `f` position the
//! rule has one earlier branch (plan 03's `f` unit): a frame line prints
//! `Nf`, ahead of `Nbar`, checked by reading back — the frame prints only
//! when it resolves exactly to the tick again. A document that declared
//! `:fps` and wrote no `f` position takes no branch at all: its
//! positions print exactly as the rule always printed them.
//!
//! **A DURATION goes through `map.spellDuration` with its own `:at`**,
//! because plan 03 measures one from the form's own `:at` and a bar is
//! not the same length everywhere: `Nbar` when both ends sit on bar
//! lines (the honest count of bars between them), else the delta's own
//! `Nq` / `Nt`. In a document that wrote frames, `Nf` when both ends sit
//! on frame lines, the same shape at the document's rate. That is
//! exactly the set of spellings the bridge's `durationTicks` inverts
//! from the same anchor, which is what keeps the round trip an identity
//! across a meter change.
//!
//! **A default is not printed.** `:end hold`, `:vel 100`, `:repeat 1`,
//! `:transpose 0`, `:ease linear`, `:offset 0` and a `:target` equal to
//! the lane's `:name` are all read back from the manifest (or, for the
//! last, from the sibling key), so writing them would be noise that says
//! nothing. `:kind` is the exception and is always written: it is the
//! discriminant that gates which keys exist, and the manifest asks for
//! it ahead of them.
//!
//! **Numbers are SJON's own spelling**, `Printer.formatNumberInto`'s
//! rule restated because that function is private: an integral value
//! under 2^53 prints as an integer and everything else takes `{d}`,
//! which is the shortest decimal that reads back as the same float. An
//! f32 slot formats AS f32, so `0.2` stays `0.2` rather than becoming
//! the f64 expansion of an f32.
//!
//! **A relation prints as it was written.** A position written against a
//! landmark — `(start close)`, `(end close -1b)`, `(at-cue accent
//! 0.25b)` — carries no spelling in the tick it resolved to, and a
//! literal would be left behind by the next move of its landmark; so the
//! relation is written back whole, its offset in its own unit and an
//! omitted one still omitted. The same holds of a section's `:until`,
//! which is a position, and of a cue's `:id`, printed before the `:name`
//! it sits beside in the manifest. `Doc` keeps each of them beside the
//! tick (`Value.zig`) for exactly this.

const std = @import("std");
const sjon = @import("sjon");

const Schema = @import("../Schema.zig");
const Pos = @import("../time/Pos.zig");
const Relations = @import("../time/Relations.zig");
const TimeMap = @import("../time/TimeMap.zig");
const Doc = @import("Value.zig");
const bridge_it = @import("bridge_it.zig");
const bridge_smf = @import("bridge_smf.zig");
const fromSjon = @import("fromSjon.zig");
const skeleton = @import("skeleton.zig");

const testing = std.testing;

/// Printing can only fail the way any allocation fails.
pub const Error = error{OutOfMemory};

pub const Options = struct {
    /// Whether an inline dump's heads carry their tier's namespace
    /// (`(it/module …)` rather than `(module …)`). Qualified is the
    /// default because it is the spelling that survives composition with
    /// midivia's full manifest, whose `note` verb collides with
    /// tempura's (plan 02, "The `note` collision with midivia").
    ///
    /// It governs the two file tiers and nothing else.
    qualify: bool = true,
};

/// The canonical text of `doc`, owned by the caller.
///
/// `map` is the document's own `TimeMap` — the one `fromSource` returned
/// beside it — because a tick's spelling is a question only a bar table
/// can answer.
pub fn print(
    gpa: std.mem.Allocator,
    doc: *const Doc.Doc,
    map: *const TimeMap.TimeMap,
    opts: Options,
) Error![]u8 {
    doc.invariants();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var p: Printer = .{ .gpa = gpa, .out = &out, .doc = doc, .map = map, .opts = opts };
    try p.document();
    return out.toOwnedSlice(gpa);
}

/// The binding keys of `address` — everything after `:from <anchor>` —
/// in the canonical spelling, appended to `out` (which the caller owns
/// and frees with the `gpa` it passes).
///
/// ONE owner. The printer spells a binding here, and so do the two
/// residue writers that emit a binding a later load reads back: the
/// stale-lane rebind (`residue/reconcile.zig`) and the message tail
/// (`residue/it.zig`). Three spellings had drifted — the rebind wrote
/// `:fx "{c}"` unescaped, so a lane bound at `:fx "\""` came back as
/// text that does not parse — and a disagreement makes a dump
/// non-idempotent. A `.mid` address is `:track N :ch C` (one channel is
/// `:ch 2`, several `:ch [1 2]`, 1-based as the document counts), then
/// `:key` and the one curve key that narrow it; a `.it` address is
/// `:channel N`, `:column` and `:fx`, the letter quoted through SJON's
/// own escaper.
pub fn appendAddressKeys(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    address: Doc.Address,
) Error!void {
    switch (address) {
        .smf => |s| {
            try out.print(gpa, " :track {d} :ch ", .{s.track});
            if (s.ch.count() == 1) {
                try out.print(gpa, "{d}", .{@as(u8, s.ch.first()) + 1});
            } else {
                try out.append(gpa, '[');
                var it = s.ch.iterator();
                var sep = false;
                while (it.next()) |c| {
                    if (sep) try out.append(gpa, ' ');
                    sep = true;
                    try out.print(gpa, "{d}", .{@as(u8, c) + 1});
                }
                try out.append(gpa, ']');
            }
            if (s.key) |k| try out.print(gpa, " :key {d}", .{k});
            if (s.curve) |c| try appendCurveKey(gpa, out, c);
        },
        .it => |s| {
            try out.print(gpa, " :channel {d}", .{@as(u8, s.channel) + 1});
            if (s.column) |col| try out.print(gpa, " :column {t}", .{col});
            if (s.fx) |letter| {
                try out.appendSlice(gpa, " :fx ");
                try sjon.StringEscape.appendQuoted(out, gpa, &[_]u8{letter});
            }
        },
    }
}

/// The one key that names a MIDI surface — `:cc N`, `:cc [MSB LSB]`,
/// `:bend true`, `:pressure true` or `:velocity true` — appended to
/// `out`: a bound address's narrowing key, and a native curve lane's own
/// `:cc`, spelled alike.
pub fn appendCurveKey(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    curve: Doc.SmfCurve,
) Error!void {
    switch (curve) {
        .cc => |n| try out.print(gpa, " :cc {d}", .{n}),
        .cc14 => |pair| try out.print(gpa, " :cc [{d} {d}]", .{ pair[0], pair[1] }),
        .bend => try out.appendSlice(gpa, " :bend true"),
        .pressure => try out.appendSlice(gpa, " :pressure true"),
        .velocity => try out.appendSlice(gpa, " :velocity true"),
    }
}

/// A relation as its author wrote it — `(start close)`, `(end close -1b)`,
/// `(at-cue accent 0.25b)` — appended to `out`, for the caller's `gpa`.
///
/// ONE owner. The canonical printer spells a relation here, and so does
/// the message tail (`residue/it.zig`), which feeds the bytes through its
/// own escaping; the spelling itself is `Relation.write`'s. Two spellings
/// would make a tail's `(section …)` a different document from the print's.
pub fn appendRelation(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    rel: Doc.Relation,
) Error!void {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    // An `Allocating` writer fails for exactly one reason, a failed
    // allocation, which is this function's one error too.
    rel.write(&text.writer) catch return error.OutOfMemory;
    return out.appendSlice(gpa, text.written());
}

/// A position literal as its author wrote it — the number by the rule
/// every number here takes, in its own unit — appended to `out`. What a
/// section's `:until` prints: a position, not the tick it resolved to.
pub fn appendLiteral(gpa: std.mem.Allocator, out: *std.ArrayList(u8), lit: Pos.Literal) Error!void {
    var buf: [std.fmt.float.bufferSize(.decimal, f64) + 4]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    // `{d}`'s decimal is never wider than the formatter's own bound, and
    // a unit is at most three letters: the fixed writer cannot fill this.
    Relations.writeLiteral(&w, lit) catch unreachable;
    return out.appendSlice(gpa, w.buffered());
}

const Printer = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    doc: *const Doc.Doc,
    map: *const TimeMap.TimeMap,
    opts: Options,

    // ---- the document -------------------------------------------------

    fn document(self: *Printer) Error!void {
        const d = self.doc;

        try self.raw("(timeline");
        if (d.title) |t| {
            try self.raw(" :title ");
            try self.string(t);
        }
        if (d.length) |tick| {
            try self.raw(" :length ");
            try self.pos(tick);
        }
        if (d.end != .hold) try self.raw(" :end loop");
        if (d.conductor) |c| {
            try self.raw(" :conductor ");
            try self.raw(c);
        }
        if (d.frame_rate) |rate| {
            try self.raw(" :fps ");
            if (rate.den == 1) {
                try self.int(rate.num);
            } else {
                try self.raw("[");
                try self.int(rate.num);
                try self.raw(" ");
                try self.int(rate.den);
                try self.raw("]");
            }
        }
        try self.raw(")\n");

        try self.group(d.anchors.len > 0);
        for (d.anchors) |a| {
            try self.anchor(a);
            // An inline dump follows the anchor it pairs with, because
            // the pairing IS positional (plan 02, "(anchor …)"): the
            // print has to read back as the same document.
            try self.tiers(a.id);
        }

        try self.group(d.tempo.len > 0 or d.meter.len > 0);
        for (d.tempo) |t| try self.tempoPoint(t);
        for (d.meter) |m| try self.meterPoint(m);

        try self.group(d.sections.len > 0);
        for (d.sections) |s| try self.section(s);

        try self.group(d.cues.len > 0);
        for (d.cues) |c| try self.cue(c);

        try self.lanesGroup();

        try self.group(d.phrases.len > 0);
        for (d.phrases) |ph| try self.phrase(ph);

        try self.group(d.passthrough.len > 0);
        for (d.passthrough) |pt| {
            for (pt.comments) |c| {
                try self.raw(c);
                try self.raw("\n");
            }
            try self.raw(pt.text);
            try self.raw("\n");
        }
    }

    /// The lanes group carries the placements too, in the order the
    /// document wrote them: a place's `lane_offset` counts the lane
    /// roots before it, so walking `0..=lanes.len` and printing the
    /// places whose offset is `i` before lane `i` puts them back
    /// between the same lanes. After the last lane, offset `lanes.len`
    /// prints.
    fn lanesGroup(self: *Printer) Error!void {
        const d = self.doc;
        try self.group(d.lanes.len > 0 or d.places.len > 0);
        for (0..d.lanes.len + 1) |i| {
            for (d.places) |p| {
                if (p.lane_offset != i) continue;
                try self.place(p);
                try self.raw("\n");
            }
            if (i < d.lanes.len) {
                try self.lane(d.lanes[i], 0);
                try self.raw("\n");
            }
        }
    }

    /// The inline dump paired with `id`, qualified, printed straight
    /// after its anchor.
    fn tiers(self: *Printer, id: Doc.AnchorId) Error!void {
        for (self.doc.midi) |*tier| {
            if (!std.mem.eql(u8, tier.anchor, id)) continue;
            const text = try bridge_smf.sequenceToForms(
                self.gpa,
                &tier.sequence,
                null,
                .{ .qualify = self.opts.qualify },
            );
            defer self.gpa.free(text);
            try self.raw(text);
        }
        for (self.doc.it) |*tier| {
            if (!std.mem.eql(u8, tier.anchor, id)) continue;
            const text = try bridge_it.moduleToForms(
                self.gpa,
                &tier.module,
                .{ .qualify = self.opts.qualify },
            );
            defer self.gpa.free(text);
            try self.raw(text);
        }
    }

    /// A blank line before a non-empty group, so the reading order of
    /// plan 02's example survives the print.
    fn group(self: *Printer, nonempty: bool) Error!void {
        if (nonempty) try self.raw("\n");
    }

    // ---- the forms ----------------------------------------------------

    fn anchor(self: *Printer, a: Doc.Anchor) Error!void {
        try self.raw("(anchor :id ");
        try self.raw(a.id);
        try self.raw(" :kind ");
        try self.raw(@tagName(a.kind));
        try self.raw(" :file ");
        try self.string(a.file);
        if (a.size) |size| {
            try self.raw(" :size ");
            try self.int(size);
        }
        if (a.sha256_src) |hex| {
            try self.raw(" :sha256 ");
            try self.string(hex);
        }
        try self.raw(")\n");
    }

    fn tempoPoint(self: *Printer, t: Doc.TempoPoint) Error!void {
        try self.raw("(tempo-point :at ");
        // A map point's `:at` is a `grid-position`, which refuses `f` as
        // it refuses `s` — so it prints frame-free however frame-fluent
        // the document is, or the dump would not reload.
        try self.posGrid(t.tick);
        switch (t.tempo) {
            .us => |u| {
                try self.raw(" :us ");
                try self.int(u);
            },
            .qpm => |q| {
                try self.raw(" :qpm ");
                try self.double(q);
            },
        }
        try self.raw(")\n");
    }

    fn meterPoint(self: *Printer, m: Doc.MeterPoint) Error!void {
        try self.raw("(meter-point :at ");
        try self.posGrid(m.tick);
        try self.raw(" :sig [");
        try self.int(m.n);
        try self.raw(" ");
        try self.int(m.d);
        try self.raw("])\n");
    }

    /// A `:until` section is closed by the position its author wrote — a
    /// literal or a relation — and a `:dur` one by its length, as always.
    fn section(self: *Printer, s: Doc.Section) Error!void {
        try self.raw("(section :name ");
        try self.raw(s.name);
        try self.raw(" :at ");
        try self.position(s.at, s.at_rel);
        if (s.until) |until| {
            try self.raw(" :until ");
            switch (until) {
                .literal => |lit| try appendLiteral(self.gpa, self.out, lit),
                .relation => |rel| try appendRelation(self.gpa, self.out, rel),
            }
        } else {
            try self.raw(" :dur ");
            try self.dur(s.dur, s.at);
        }
        try self.raw(")\n");
    }

    /// `:id` first, where the manifest declares it, then the label.
    fn cue(self: *Printer, c: Doc.Cue) Error!void {
        try self.raw("(cue");
        if (c.id) |id| {
            try self.raw(" :id ");
            try self.raw(id);
        }
        try self.raw(" :name ");
        try self.string(c.name);
        try self.raw(" :at ");
        try self.position(c.at, c.at_rel);
        try self.raw(")\n");
    }

    /// The `:at` of anything placed on the timeline: the relation it was
    /// written as, or the tick by plan 03's rule.
    fn position(self: *Printer, at: i64, rel: ?Doc.Relation) Error!void {
        if (rel) |r| return appendRelation(self.gpa, self.out, r);
        return self.pos(at);
    }

    fn phrase(self: *Printer, ph: Doc.Phrase) Error!void {
        try self.raw("(phrase :name ");
        try self.raw(ph.name);
        try self.raw(" :length ");
        try self.pos(ph.length);
        for (ph.lanes) |l| {
            try self.raw("\n");
            try self.lane(l, 2);
        }
        try self.raw(")\n");
    }

    /// One `(place …)`: the phrase, its landing, the repeat when it is not
    /// one, and one indented bind per line. The closing paren sits on its
    /// own line, as a phrase's does, so a placement reads as a block.
    fn place(self: *Printer, p: Doc.Place) Error!void {
        try self.raw("(place :phrase ");
        try self.raw(p.phrase);
        try self.raw(" :at ");
        try self.position(p.at, p.at_rel);
        if (p.repeat != 1) {
            try self.raw(" :repeat ");
            try self.int(p.repeat);
        }
        for (p.binds) |b| {
            try self.raw("\n  ");
            try self.bind(b);
        }
        // No trailing newline: the lanes group supplies one per form, as
        // it does for a lane.
        try self.raw("\n)");
    }

    /// One `(bind …)`: the lane, its target, and — an events lane's bind
    /// only — the output it writes and the value the target holds before
    /// the first event.
    fn bind(self: *Printer, b: Doc.Bind) Error!void {
        try self.raw("(bind :lane ");
        try self.raw(b.lane);
        try self.raw(" :target ");
        try self.raw(b.target);
        if (b.output) |output| {
            try self.raw(" :output ");
            try self.raw(@tagName(output));
        }
        if (b.idle) |idle| {
            try self.raw(" :idle ");
            if (idle.ncomp <= 1) {
                try self.single(idle.value[0]);
            } else {
                try self.raw("[");
                for (idle.value[0..idle.ncomp], 0..) |v, i| {
                    if (i > 0) try self.raw(" ");
                    try self.single(v);
                }
                try self.raw("]");
            }
        }
        try self.raw(")");
    }

    /// One `(lane …)`. Inside a phrase (`indent > 0`) the lane carries
    /// content only, so `:target` and the binding are not written: the
    /// placing lane's target applies and `:from` there would be
    /// `phrase_lane_bound`.
    fn lane(self: *Printer, l: Doc.Lane, indent: usize) Error!void {
        const in_phrase = indent > 0;
        try self.pad(indent);
        try self.raw("(lane :name ");
        try self.raw(l.name);
        // The discriminant is written BEFORE the keys it gates, which is
        // the manifest's own rule (a variant key ahead of its
        // discriminant is `unknown_key`).
        try self.raw(" :kind ");
        try self.raw(@tagName(l.kind));
        if (!in_phrase and !std.mem.eql(u8, l.target, l.name)) {
            try self.raw(" :target ");
            try self.raw(l.target);
        }
        if (l.binding) |b| try self.binding(b);
        if (l.range) |r| {
            try self.raw(" :range [");
            try self.single(r[0]);
            try self.raw(" ");
            try self.single(r[1]);
            try self.raw("]");
        }
        if (l.cc) |c| try self.smfCurve(c);
        if (l.query_src) |q| {
            try self.raw(" :query ");
            try self.raw(q);
        }
        if (l.expr_src) |e| {
            try self.raw(" :expr ");
            try self.raw(e);
        }
        try self.children(l, indent);
        try self.raw(")");
    }

    /// One MIDI surface, as a lane spells it: a bound lane's read
    /// address, or a native curve lane's own `:cc`.
    fn smfCurve(self: *Printer, c: Doc.SmfCurve) Error!void {
        return appendCurveKey(self.gpa, self.out, c);
    }

    fn binding(self: *Printer, b: Doc.Binding) Error!void {
        try self.raw(" :from ");
        try self.raw(b.anchor);
        try appendAddressKeys(self.gpa, self.out, b.address);
    }

    /// A lane's children, on their own lines and SORTED BY `:at`.
    ///
    /// One interleaved stream, not four: a lane reads as the order it
    /// sounds in. Ties break by kind (note, keyframe, clip, event) and
    /// then by the order they were read, so the sort is total and the
    /// same value always prints the same bytes.
    fn children(self: *Printer, l: Doc.Lane, indent: usize) Error!void {
        const total = l.notes.len + l.keyframes.len + l.clips.len + l.events.len;
        if (total == 0) return;

        const order = try self.gpa.alloc(Child, total);
        defer self.gpa.free(order);
        var n: usize = 0;
        for (l.notes, 0..) |c, i| {
            order[n] = .{ .at = c.at, .kind = 0, .idx = @intCast(i) };
            n += 1;
        }
        for (l.keyframes, 0..) |c, i| {
            order[n] = .{ .at = c.at, .kind = 1, .idx = @intCast(i) };
            n += 1;
        }
        for (l.clips, 0..) |c, i| {
            order[n] = .{ .at = c.at, .kind = 2, .idx = @intCast(i) };
            n += 1;
        }
        for (l.events, 0..) |c, i| {
            order[n] = .{ .at = c.at, .kind = 3, .idx = @intCast(i) };
            n += 1;
        }
        std.mem.sort(Child, order, {}, Child.before);

        for (order) |c| {
            try self.raw("\n");
            try self.pad(indent + 2);
            switch (c.kind) {
                0 => try self.note(l.notes[c.idx]),
                1 => try self.keyframe(l.keyframes[c.idx]),
                2 => try self.clip(l.clips[c.idx]),
                else => try self.event(l.events[c.idx]),
            }
        }
    }

    const Child = struct {
        at: i64,
        kind: u2,
        idx: u32,

        fn before(_: void, a: Child, b: Child) bool {
            if (a.at != b.at) return a.at < b.at;
            if (a.kind != b.kind) return a.kind < b.kind;
            return a.idx < b.idx;
        }
    };

    fn note(self: *Printer, c: Doc.Note) Error!void {
        try self.raw("(note :at ");
        try self.position(c.at, c.at_rel);
        try self.raw(" :dur ");
        try self.dur(c.dur, c.at);
        try self.raw(" :key ");
        try self.int(c.key);
        if (c.vel != 100) {
            try self.raw(" :vel ");
            try self.int(c.vel);
        }
        if (c.ch != 0) {
            try self.raw(" :ch ");
            try self.int(@as(u8, c.ch) + 1);
        }
        if (c.off_vel) |v| {
            try self.raw(" :off-vel ");
            try self.int(v);
        }
        try self.raw(")");
    }

    /// A point event: its position and nothing else.
    fn event(self: *Printer, c: Doc.Event) Error!void {
        try self.raw("(event :at ");
        try self.position(c.at, c.at_rel);
        try self.raw(")");
    }

    fn keyframe(self: *Printer, c: Doc.Keyframe) Error!void {
        try self.raw("(keyframe :at ");
        try self.position(c.at, c.at_rel);
        try self.raw(" :value ");
        if (c.ncomp <= 1) {
            try self.single(c.value[0]);
        } else {
            try self.raw("[");
            for (c.value[0..c.ncomp], 0..) |v, i| {
                if (i > 0) try self.raw(" ");
                try self.single(v);
            }
            try self.raw("]");
        }
        if (!std.mem.eql(u8, c.ease_src, "linear")) {
            try self.raw(" :ease ");
            try self.raw(c.ease_src);
        }
        try self.raw(")");
    }

    fn clip(self: *Printer, c: Doc.Clip) Error!void {
        try self.raw("(clip :at ");
        try self.position(c.at, c.at_rel);
        try self.raw(" :phrase ");
        try self.raw(c.phrase);
        if (c.repeat != 1) {
            try self.raw(" :repeat ");
            try self.int(c.repeat);
        }
        // Both are durations anchored at this clip's own `:at`, the
        // tick the phrase-local time starts at on this timeline — the
        // same anchor the bridge resolved them from.
        if (c.offset != 0) {
            try self.raw(" :offset ");
            try self.dur(c.offset, c.at);
        }
        if (c.length) |len| {
            try self.raw(" :length ");
            try self.dur(len, c.at);
        }
        if (c.transpose != 0) {
            try self.raw(" :transpose ");
            try self.int(c.transpose);
        }
        try self.raw(")");
    }

    // ---- atoms ----------------------------------------------------------

    fn raw(self: *Printer, text: []const u8) Error!void {
        return self.out.appendSlice(self.gpa, text);
    }

    fn pad(self: *Printer, n: usize) Error!void {
        try self.out.appendNTimes(self.gpa, ' ', n);
    }

    fn string(self: *Printer, text: []const u8) Error!void {
        // SJON's own escaping, so a title with a quote or a newline in it
        // reads back as itself.
        return sjon.StringEscape.appendQuoted(self.out, self.gpa, text);
    }

    /// A tick, by plan 03's printer rule.
    fn pos(self: *Printer, tick: i64) Error!void {
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        // `spell` writes at most a sign, 19 digits and a unit; the only
        // failure a fixed writer has is a full buffer, which this one
        // cannot reach.
        self.map.spell(&w, tick) catch unreachable;
        return self.raw(w.buffered());
    }

    /// A tick on a form whose `:at` is a `grid-position` — the two map
    /// points — spelled frame-free (`TimeMap.spellGrid`): the schema
    /// refuses `f` there as it refuses `s`, so the print must not offer
    /// one however frame-fluent the document is.
    fn posGrid(self: *Printer, tick: i64) Error!void {
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        // `spellGrid` writes `Pos.spell`'s frame-free text — at most a
        // sign, nineteen integer digits, a point, ten fraction digits
        // and a unit — so the fixed writer's one failure, a full buffer,
        // is out of reach at 64 bytes.
        self.map.spellGrid(&w, tick) catch unreachable;
        return self.raw(w.buffered());
    }

    /// A duration measured from `at`, by the same rule (plan 03's, via
    /// `TimeMap.spellDuration`). Never `map.spell`: a tick count that
    /// happens to be a bar line at the ORIGIN is not a bar from here.
    fn dur(self: *Printer, ticks: i64, at: i64) Error!void {
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        // `spellDuration` writes what `spell` does — a sign, at most 19
        // digits and a unit — so the fixed writer's one failure, a full
        // buffer, is out of reach at 64 bytes.
        self.map.spellDuration(&w, ticks, at) catch unreachable;
        return self.raw(w.buffered());
    }

    fn int(self: *Printer, v: anytype) Error!void {
        var buf: [32]u8 = undefined;
        // The widest integer printed here is an i64: a sign and 19 digits,
        // 20 bytes, into 32.
        const text = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
        return self.raw(text);
    }

    fn double(self: *Printer, x: f64) Error!void {
        var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        return self.raw(formatF64(&buf, x));
    }

    fn single(self: *Printer, x: f32) Error!void {
        var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
        return self.raw(formatF32(&buf, x));
    }
};

/// SJON's `Printer.formatNumberInto`, restated: an integral value under
/// the f64 exact-integer ceiling prints as an integer, and everything
/// else takes `{d}` — the shortest decimal that reads back as the same
/// float. Restated rather than called because that function is private
/// to SJON's printer; the test below pins the two against each other
/// through SJON's own parser.
fn formatF64(buf: []u8, x: f64) []const u8 {
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x > 0) "inf" else "-inf";
    const safe_int_max: f64 = @floatFromInt(@as(i64, 1) << 53);
    if (@floor(x) == x and @abs(x) < safe_int_max) {
        // An integer under 2^53 is at most 16 digits and a sign, and every
        // caller's buffer is `bufferSize(.decimal, f64)` bytes, which is
        // wider than that.
        return std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(x))}) catch unreachable;
    }
    // `bufferSize(.decimal, f64)` IS the bound on a decimal f64: the
    // buffer was sized by the formatter for its own widest output.
    return std.fmt.bufPrint(buf, "{d}", .{x}) catch unreachable;
}

/// The same rule for an f32 slot (`:value`, `:range`), formatted AS f32.
///
/// The width matters: `0.2` held as an f32 is not `0.2` held as an f64,
/// so `{d}` on the promoted double would print `0.20000000298023224`.
/// The shortest decimal that reads back as the same f32 is `0.2`, and
/// `repr f32` is what the slot declares — so the f32 is what is spelled.
fn formatF32(buf: []u8, x: f32) []const u8 {
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x > 0) "inf" else "-inf";
    const safe_int_max: f32 = @floatFromInt(@as(i32, 1) << 24);
    if (@floor(x) == x and @abs(x) < safe_int_max) {
        // An integer under 2^24 is at most 8 digits and a sign, into a
        // buffer sized for a decimal f64.
        return std.fmt.bufPrint(buf, "{d}", .{@as(i32, @intFromFloat(x))}) catch unreachable;
    }
    // A decimal f32 is never wider than a decimal f64, and the buffer is
    // `bufferSize(.decimal, f64)`.
    return std.fmt.bufPrint(buf, "{d}", .{x}) catch unreachable;
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

/// A loaded document and its print — the one fixture shape every test
/// below needs. The `Schema` stays the caller's, since it is the one
/// thing here that outlives everything built against it.
const Loaded = struct {
    res: fromSjon.Result,
    text: []u8,

    fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        self.res.deinit();
    }
};

/// Load `source`, require silence, and print it.
fn loaded(gpa: std.mem.Allocator, schema: *const Schema, source: [:0]const u8) !Loaded {
    var res = try fromSjon.fromSource(gpa, schema, source, null);
    errdefer res.deinit();
    if (res.diags.items().len != 0) {
        for (res.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
        return error.UnexpectedDiagnostics;
    }
    const text = try print(gpa, &res.doc, &res.map, .{});
    return .{ .res = res, .text = text };
}

/// The plan's own example, as `examples/native.sjon` ships it.
fn readExample(gpa: std.mem.Allocator) ![:0]u8 {
    const repo_root = @import("build_options").repo_root;
    const path = try std.fs.path.join(gpa, &.{ repo_root, "examples", "native.sjon" });
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1024 * 1024));
    defer gpa.free(bytes);
    return gpa.dupeZ(u8, bytes);
}

test "toSjon: examples/native.sjon loads clean and prints every form it holds" {
    const gpa = testing.allocator;
    const source = try readExample(gpa);
    defer gpa.free(source);

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    for ([_][]const u8{
        "(timeline ",
        "(anchor ",
        "(tempo-point ",
        "(meter-point ",
        "(section ",
        "(cue ",
        "(lane ",
        "(note ",
        "(keyframe ",
        "(clip ",
        "(phrase ",
        "(control ",
        "(target ",
    }) |form| {
        if (std.mem.indexOf(u8, fx.text, form) == null) {
            std.debug.print("\nthe print is missing {s}:\n{s}\n", .{ form, fx.text });
            return error.FormNotPrinted;
        }
    }
}

/// The property of plan 02 phase 3: `fromSource(print(d)) ≡ d`, and the
/// print of THAT is the same bytes — the canonical text is a fixed
/// point, not merely something equivalent.
fn expectRoundTrip(gpa: std.mem.Allocator, schema: *const Schema, source: [:0]const u8) !void {
    var fx = try loaded(gpa, schema, source);
    defer fx.deinit(gpa);

    const reread = try gpa.dupeZ(u8, fx.text);
    defer gpa.free(reread);

    var again = try fromSjon.fromSource(gpa, schema, reread, null);
    defer again.deinit();
    if (again.diags.items().len != 0) {
        for (again.diags.items()) |d| std.debug.print("  {t}: {s}\n", .{ d.code, d.message });
        std.debug.print("text:\n{s}\n", .{fx.text});
        return error.PrintDoesNotReload;
    }

    if (!fx.res.doc.eql(&again.doc)) {
        std.debug.print("\nthe print does not read back as the same document:\n{s}\n", .{fx.text});
        return error.RoundTripDrifted;
    }
    try testing.expectEqual(fx.res.map.length, again.map.length);

    const twice = try print(gpa, &again.doc, &again.map, .{});
    defer gpa.free(twice);
    try testing.expectEqualStrings(fx.text, twice);
}

test "toSjon: the print reads back as the same document, field for field" {
    const gpa = testing.allocator;
    const source = try readExample(gpa);
    defer gpa.free(source);

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    try expectRoundTrip(gpa, &schema, source);
}

test "toSjon: a native curve lane's :cc is read, kept and printed back" {
    // Plan 08: a native curve lane renders onto `--cc` OR the lane's own
    // `:cc`. Until 2026-09-21 the manifest accepted the key on a native
    // lane and `fromSjon` read it only inside a binding, so it was
    // validated and then dropped — and `--cc` was one controller for
    // every curve lane in the document, so two of them collided on it.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source: [:0]const u8 =
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve :cc 74
        \\  (keyframe :at 0q :value 0.2))
        \\(lane :name shine :kind curve :cc [1 33] :range [0 1]
        \\  (keyframe :at 0q :value 0.2))
    ;
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    try testing.expectEqual(Doc.SmfCurve{ .cc = 74 }, fx.res.doc.lanes[0].cc.?);
    try testing.expectEqual(Doc.SmfCurve{ .cc14 = .{ 1, 33 } }, fx.res.doc.lanes[1].cc.?);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":cc 74") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":cc [1 33]") != null);
    try expectRoundTrip(gpa, &schema, source);
}

test "toSjon: a non-canonical spelling round-trips through its normalised one" {
    // `512q` is 128 bars of [4 4], and the printer spells a bar line as a
    // bar. The AUTHORED spelling is therefore not what comes back —
    // which is the printer's rule doing its job (plan 03: "only the
    // printer is constrained") — and the property is about the document,
    // not about the typing. Every position here is written in a unit the
    // printer would not have chosen.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source: [:0]const u8 =
        \\(timeline :title "off the canon" :length 512q :end loop)
        \\(tempo-point :at 0t :qpm 125)
        \\(meter-point :at 0q :sig [4 4])
        \\(section :name intro :at 0b :dur 64q)
        \\(cue :name "bar 41" :at 160b)
        \\(lane :name flash :kind notes
        \\  (note :at 0t :dur 46126080t :key "C4" :vel 100)
        \\  (clip :at 32b :phrase fill :repeat 2 :offset 0q))
        \\(phrase :name fill :length 4q
        \\  (lane :name flash
        \\    (note :at 0b :dur 1b :key 38)))
    ;
    try expectRoundTrip(gpa, &schema, source);

    // And the normalisation really happened: the tick is the same, the
    // spelling is the printer's.
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":length 128bar") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":length 512q") == null);
    // `:dur 64q` at bar 0 is sixteen bars, and prints as the bar count.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":at 0bar :dur 16bar") != null);
}

test "toSjon: a duration is spelled from its own :at, across a meter change" {
    // The printer's half of plan 03's "measured from the form's own
    // `:at`": bars 0-1 are [3 4] and bar 2 on is [4 4], so the SAME four
    // quarters are `1bar` from bar 2 and are not a bar at all from bar 0.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source: [:0]const u8 =
        \\(timeline :length 8bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [3 4])
        \\(meter-point :at 2bar :sig [4 4])
        \\(section :name a :at 0bar :dur 1bar)
        \\(section :name b :at 2bar :dur 1bar)
        \\(section :name c :at 1bar :dur 2bar)
        \\(lane :name flash :kind notes
        \\  (note :at 2bar :dur 4q :key 36))
    ;
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    try testing.expect(
        std.mem.indexOf(u8, fx.text, "(section :name a :at 0bar :dur 1bar)") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, fx.text, "(section :name b :at 2bar :dur 1bar)") != null,
    );
    try testing.expect(
        std.mem.indexOf(u8, fx.text, "(section :name c :at 1bar :dur 2bar)") != null,
    );
    // Four quarters from bar 2 IS a bar there, and the printer says so.
    try testing.expect(std.mem.indexOf(u8, fx.text, "(note :at 2bar :dur 1bar :key 36)") != null);

    try expectRoundTrip(gpa, &schema, source);
}

test "toSjon: positions print by the rule — Nbar on a bar line, Nq when it terminates, else Nt" {
    const gpa = testing.allocator;

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline :length 16bar :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(cue :name "bar" :at 16bar)
        \\(cue :name "quarter" :at 2.5q)
        \\(cue :name "triplet" :at 15375360t)
    );
    defer fx.deinit(gpa);

    try testing.expect(std.mem.indexOf(u8, fx.text, ":at 16bar") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":at 2.5q") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":at 15375360t") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":length 16bar") != null);
}

test "toSjon: a document that wrote frames prints frames" {
    // Plan 03's per-document rule: in a document whose rate is declared
    // AND that wrote an `f` position, a frame line prints `Nf` AHEAD of
    // `Nbar` — a document that wrote frames reads in frames. The
    // frames-25 shape (plan 03's corpus case) as a unit test: at 25 fps
    // under `:qpm 300` a frame is 9 225 216 ticks exactly, so `20f` is
    // 184 504 320 — which is also `1bar`, and the frame wins.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline :fps 25)
        \\(tempo-point :at 0q :qpm 300)
        \\(meter-point :at 0bar :sig [4 4])
        \\(cue :name "twenty" :at 20f)
        \\(cue :name "origin" :at 0f)
        \\(cue :name "half" :at 2.5f)
    );
    defer fx.deinit(gpa);

    // The frame spellings, and the old ones refused for those forms.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"twenty\" :at 20f)") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"twenty\" :at 1bar)") == null);
    // Tick 0 is bar 0 AND frame 0; the frame wins there too.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"origin\" :at 0f)") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"origin\" :at 0bar)") == null);
    // A HALF frame is a frame line like any other: `f` is a decimal unit,
    // and the one exactness rule covers integers and fractions alike.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"half\" :at 2.5f)") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":name \"half\" :at 0.5q)") == null);
}

test "toSjon: a rate alone — the positions stay in the old spelling, the header retains the rate" {
    // The golden-protection half of the per-document rule: `wrote` is
    // false, no branch fires, and every position spells exactly as the
    // rate-free rule always spelled it. The one new byte is the rate
    // itself on the header — authored content the print has to carry or
    // it would not read back as the same document (`Doc.eql` compares
    // `frame_rate`). The positions are the point: none of them is a
    // frame spelling.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline :fps 25 :length 2bar :end loop)
        \\(tempo-point :at 0q :qpm 300)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name intro :at 0bar :dur 1bar)
        \\(cue :name "half" :at 2.5q)
        \\(lane :name flash :kind notes
        \\  (note :at 1bar :dur 0.5q :key 36))
    );
    defer fx.deinit(gpa);

    try testing.expectEqualStrings(
        \\(timeline :length 2bar :end loop :fps 25)
        \\
        \\(tempo-point :at 0bar :qpm 300)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(section :name intro :at 0bar :dur 1bar)
        \\
        \\(cue :name "half" :at 2.5q)
        \\
        \\(lane :name flash :kind notes
        \\  (note :at 1bar :dur 0.5q :key 36))
        \\
    , fx.text);
}

test "toSjon: an f document round-trips" {
    // The full loop of the per-document rule: the header carries `:fps`,
    // every landing position prints `Nf` (so the re-read marks
    // `wrote_frames` again), and `fromSource(print(d)) ≡ d` holds — the
    // rate by the header, the ticks by the spellings, `wrote_frames`
    // excluded from `eql` as derived state. The note is the fresh
    // review's own repro shape, `:at 20f :dur 1f` at :fps 25 under
    // :qpm 300, which the float judgment once answered
    // `frame_inexact` for: 20f is tick 184 504 320 and one frame more
    // is 21/25 s = 193 729 536 exactly — a span of one whole frame —
    // so the load below meets ZERO `frame_inexact`, named as its own
    // assertion and not only through `loaded`'s required silence.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    const source: [:0]const u8 =
        \\(timeline :fps 25 :length 30f)
        \\(tempo-point :at 0q :qpm 300)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name a :at 0f :dur 20f)
        \\(cue :name "half" :at 2.5f)
        \\(lane :name flash :kind notes
        \\  (note :at 20f :dur 1f :key 36))
    ;

    var res = try fromSjon.fromSource(gpa, &schema, source, null);
    defer res.deinit();
    var inexact: usize = 0;
    for (res.diags.items()) |d| {
        if (d.code == .frame_inexact) inexact += 1;
    }
    try testing.expectEqual(@as(usize, 0), inexact);
    try testing.expect(res.doc.wrote_frames);

    try expectRoundTrip(gpa, &schema, source);
}

/// `line` is a line of the print, indentation aside — and the form's own
/// closing parenthesis ends it, whatever closes after it on the same line.
fn expectLine(fx: *const Loaded, line: []const u8) !void {
    var rest: []const u8 = fx.text;
    while (rest.len > 0) {
        const eol = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest[0..eol], " "), line)) return;
        rest = rest[@min(eol + 1, rest.len)..];
    }
    std.debug.print("\nthe print has no line `{s}`:\n{s}\n", .{ line, fx.text });
    return error.LineNotPrinted;
}

test "toSjon: a relation prints as it was written, and reads back as the same document" {
    // The printer's rule for a tick is `map.spell`'s. For a RELATION the
    // rule is the author's own text, because the tick alone cannot say
    // what the position was written against: `(end close -1b)` printed as
    // a literal would be left behind by the next move of `close`. A
    // `:until` is a position the same way, and a cue's `:id` is what
    // names it. The children are written in the order the printer sorts
    // them into, since the print is a fixed point only from its first pass.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source: [:0]const u8 =
        \\(timeline :length 16bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name close :at 16b :dur 8b)
        \\(section :name chorus :at 24b :until 52b)
        \\(section :name tail :at 40b :until (end chorus))
        \\(section :name top :at (start chorus) :dur 1b)
        \\(cue :id accent :name "Drum accent" :at 24b)
        \\(cue :name "plain" :at (end close -1b))
        \\(lane :name glow :kind curve
        \\  (keyframe :at (end close -1b) :value 0.0)
        \\  (keyframe :at (start chorus) :value 1.0)
        \\  (keyframe :at (at-cue accent 0.25b) :value 0.5))
        \\(lane :name kick :kind notes
        \\  (note :at (at-cue accent) :dur 1q :key 60)
        \\  (clip :at (end chorus -4b) :phrase fill))
        \\(phrase :name fill :length 1bar
        \\  (lane :name kick
        \\    (note :at 0q :dur 1q :key 62)))
    ;
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    // The landmark forms: a literal tick is still `map.spell`'s and a
    // `:dur` section's line is unchanged; what was a relation is the
    // relation, and a `:until` is the spelling its author chose.
    try expectLine(&fx, "(section :name close :at 4bar :dur 2bar)");
    try expectLine(&fx, "(section :name chorus :at 6bar :until 52b)");
    try expectLine(&fx, "(section :name tail :at 10bar :until (end chorus))");
    try expectLine(&fx, "(section :name top :at (start chorus) :dur 1q)");
    try expectLine(&fx, "(cue :id accent :name \"Drum accent\" :at 6bar)");
    try expectLine(&fx, "(cue :name \"plain\" :at (end close -1b))");

    // The content: an omitted offset stays omitted, and a written one
    // keeps its own unit.
    try expectLine(&fx, "(keyframe :at (end close -1b) :value 0)");
    try expectLine(&fx, "(keyframe :at (start chorus) :value 1)");
    try expectLine(&fx, "(keyframe :at (at-cue accent 0.25b) :value 0.5)");
    try expectLine(&fx, "(note :at (at-cue accent) :dur 1q :key 60)");
    try expectLine(&fx, "(clip :at (end chorus -4b) :phrase fill)");

    // …and the print is a document again — the same value, field for
    // field — whose own print is the same bytes.
    try expectRoundTrip(gpa, &schema, source);
}

test "toSjon: an origin prints as its expression was written, and reads back equal" {
    // A formula lane's `:expr` is pacer's expression, and the printer
    // writes it back VERBATIM — origins included. That is why an origin
    // needs no printer branch, and why the bytes a lowering replaces at
    // export are the author's own.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    const source: [:0]const u8 =
        \\(timeline :length 16bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name close :at 16b :dur 8b)
        \\(cue :id call :name "First call" :at 8b)
        \\(lane :name call-time :kind formula :target callAge
        \\  :expr (since (at-cue call)))
        \\(lane :name push :kind formula :target pushAmt
        \\  :expr (progress (start close) (end close) :outside clamp))
        \\(lane :name sea-time :kind formula :target seaBeat
        \\  :expr (+ 17 (since (start close))))
    ;
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    try expectLine(
        &fx,
        "(lane :name call-time :kind formula :target callAge :expr (since (at-cue call)))",
    );
    try expectLine(
        &fx,
        "(lane :name push :kind formula :target pushAmt " ++
            ":expr (progress (start close) (end close) :outside clamp))",
    );
    try expectLine(
        &fx,
        "(lane :name sea-time :kind formula :target seaBeat " ++
            ":expr (+ 17 (since (start close))))",
    );
    try expectRoundTrip(gpa, &schema, source);
}

test "toSjon: a section kept empty by bounds_reversed prints the :until its author wrote" {
    // The tick it resolved to is nothing — the section is empty — so the
    // authored `:until` is the only thing left to print, and printing it
    // keeps the document's complaint where the author can see it.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    const source: [:0]const u8 =
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name zero :at 0b :dur 0b)
        \\(section :name lit :at 4b :until 1b)
        \\(section :name rel :at 4b :until (start zero))
    ;
    var res = try fromSjon.fromSource(gpa, &schema, source, null);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 2), res.diags.count(.bounds_reversed));

    const text = try print(gpa, &res.doc, &res.map, .{});
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "(section :name lit :at 1bar :until 1b)") != null);
    try testing.expect(std.mem.indexOf(
        u8,
        text,
        "(section :name rel :at 1bar :until (start zero))",
    ) != null);

    // …and the print is the same document, with the same two complaints.
    const reread = try gpa.dupeZ(u8, text);
    defer gpa.free(reread);
    var again = try fromSjon.fromSource(gpa, &schema, reread, null);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 2), again.diags.count(.bounds_reversed));
    try testing.expect(res.doc.eql(&again.doc));
}

test "toSjon: a tempo point keeps the spelling it was authored in" {
    const gpa = testing.allocator;

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 125)
        \\(tempo-point :at 64bar :us 400000)
        \\(meter-point :at 0bar :sig [4 4])
    );
    defer fx.deinit(gpa);

    try testing.expect(std.mem.indexOf(u8, fx.text, "(tempo-point :at 0bar :qpm 125)") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, "(tempo-point :at 64bar :us 400000)") != null);
}

test "toSjon: events print with the other children, and a placement prints where it was written" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name chorus :at 24b :dur 8b)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events
        \\    (event :at 0b)
        \\    (event :at 4b))
        \\  (lane :name return-home :kind curve
        \\    (keyframe :at 0b :value 0)))
        \\(lane :name shot :kind curve
        \\  (keyframe :at 0b :value 0))
        \\(place :phrase jump :at (start chorus -1b) :repeat 3
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
        \\  (bind :lane return-home :target recall))
        \\(lane :name rest :kind curve
        \\  (keyframe :at 0b :value 0))
    );
    defer fx.deinit(gpa);

    // An event is a point: `:at` and nothing else. Plan 03's spelling
    // puts both on bar lines.
    try testing.expect(std.mem.indexOf(u8, fx.text, "(event :at 0bar)") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, "(event :at 1bar)") != null);
    // …and the two sort by `:at` like every other child.
    const first = std.mem.indexOf(u8, fx.text, "(event :at 0bar)").?;
    const second = std.mem.indexOf(u8, fx.text, "(event :at 1bar)").?;
    try testing.expect(first < second);

    // The placement, between the two root lanes it was written between:
    // its `lane_offset` is what says where.
    const before = std.mem.indexOf(u8, fx.text, "(lane :name shot").?;
    const place_at = std.mem.indexOf(u8, fx.text, "(place :phrase jump").?;
    const after = std.mem.indexOf(u8, fx.text, "(lane :name rest").?;
    try testing.expect(before < place_at and place_at < after);
    try testing.expectEqualStrings(
        "(place :phrase jump :at (start chorus -1b) :repeat 3\n" ++
            "  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])\n" ++
            "  (bind :lane return-home :target recall)\n" ++
            ")\n",
        fx.text[place_at .. place_at + std.mem.indexOfPos(
            u8,
            fx.text,
            place_at,
            ")\n(lane :name rest",
        ).? + 2 - place_at],
    );

    // The print reads back as the same value — lane offsets included —
    // and prints the same bytes again.
    const reread = try gpa.dupeZ(u8, fx.text);
    defer gpa.free(reread);
    var again = try fromSjon.fromSource(gpa, &schema, reread, null);
    defer again.deinit();
    try testing.expectEqual(@as(usize, 0), again.diags.items().len);
    try testing.expect(fx.res.doc.eql(&again.doc));
    try testing.expectEqual(@as(u32, 1), again.doc.places[0].lane_offset);
    const twice = try print(gpa, &again.doc, &again.map, .{});
    defer gpa.free(twice);
    try testing.expectEqualStrings(fx.text, twice);
}

test "toSjon: a placement with the default repeat and a declared arity prints without :repeat" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(target :name jumpAge :arity 1)
        \\(phrase :name jump :length 8b
        \\  (lane :name launch :kind events (event :at 0b)))
        \\(place :phrase jump :at 0b
        \\  (bind :lane launch :target jumpAge :output age :idle -1))
    );
    defer fx.deinit(gpa);

    try testing.expect(std.mem.indexOf(u8, fx.text, "(place :phrase jump :at 0bar") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":repeat") == null);
    try testing.expect(std.mem.indexOf(
        u8,
        fx.text,
        "(bind :lane launch :target jumpAge :output age :idle -1)",
    ) != null);
}

test "toSjon: a lane's children print sorted by :at" {
    const gpa = testing.allocator;

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve
        \\  (keyframe :at 8q :value 0.9)
        \\  (keyframe :at 0q :value 0.2))
    );
    defer fx.deinit(gpa);

    const first = std.mem.indexOf(u8, fx.text, ":at 0bar :value 0.2").?;
    const second = std.mem.indexOf(u8, fx.text, ":at 2bar :value 0.9").?;
    try testing.expect(first < second);
}

test "toSjon: the defaults the manifest declares are not printed back" {
    const gpa = testing.allocator;

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline :end hold)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name flash :kind notes :target flash
        \\  (note :at 0q :dur 1q :key 36 :vel 100 :ch 1)
        \\  (clip :at 4q :phrase fill :repeat 1 :transpose 0))
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash
        \\    (note :at 0q :dur 1q :key 38)))
    );
    defer fx.deinit(gpa);

    try testing.expect(std.mem.indexOf(u8, fx.text, ":vel") == null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":ch") == null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":repeat") == null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":transpose") == null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":ease") == null);
    // `:target` defaults to `:name`, a default the manifest cannot spell.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":target") == null);
}

test "toSjon: a pass-through root is written back verbatim, comments and all" {
    const gpa = testing.allocator;

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema,
        \\(timeline)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\; pacer's form, pass-through
        \\(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)
    );
    defer fx.deinit(gpa);

    try testing.expect(
        std.mem.indexOf(u8, fx.text, "; pacer's form, pass-through\n(control :id glow-amt :type " ++
            "slider :min 0 :max 1 :value 0.5 :target glow-amt)") != null,
    );
}

test "toSjon: the golden — plan 02's own example, canonically spelled" {
    // What the printer freezes: the reading order of plan 02's example
    // (header, anchors, the map, windows, points, lanes, phrases, the
    // pacer roots), positions by plan 03's spelling rule, and no default
    // written back. `:at 0q` prints `0bar` because tick 0 IS bar 0, and
    // `"C4"` prints `60` because a key is a number once it is read.
    //
    // The pass-through comment sits above `(target …)` rather than
    // beside `(control …)`: SJON attaches a comment to the node that
    // FOLLOWS it, so a trailing comment on one line becomes the leading
    // comment of the next root. The printer writes it where it was
    // attached, which is why printing the print is the same bytes.
    const gpa = testing.allocator;
    const source = try readExample(gpa);
    defer gpa.free(source);

    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var fx = try loaded(gpa, &schema, source);
    defer fx.deinit(gpa);

    const golden =
        \\(timeline :title "impulsos" :length 128bar :end loop)
        \\
        \\(anchor :id song :kind it :file "impulse-04.it" :size 1284403 :sha256 "9f2a…")
        \\
        \\(tempo-point :at 0bar :qpm 125)
        \\(meter-point :at 0bar :sig [4 4])
        \\
        \\(section :name intro :at 0bar :dur 16bar)
        \\(section :name drop :at 16bar :dur 32bar)
        \\
        \\(cue :name "bar 41" :at 40bar)
        \\
        \\(lane :name kick :kind notes :from song :channel 3)
        \\(lane :name bass-vol :kind curve :from song :channel 5 :column vol :range [0 1])
        \\(lane :name flash :kind notes
        \\  (note :at 0bar :dur 0.5q :key 36 :vel 110)
        \\  (note :at 1q :dur 0.5q :key 60 :vel 90)
        \\  (clip :at 8bar :phrase fill :repeat 2))
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0bar :value [0.2 0.2 0.2] :ease hold)
        \\  (keyframe :at 1bar :value [0.9 0.9 0.9] :ease in-cubic)
        \\  (keyframe :at 2bar :value [0.1 0.2 0.3] :ease (spring :damping 0.5)))
        \\(lane :name hats :kind query :query (euclid 3 8 1))
        \\(lane :name pulse :kind formula :expr (sin (* beat 6.2832)))
        \\
        \\(phrase :name fill :length 1bar
        \\  (lane :name flash :kind notes
        \\    (note :at 0bar :dur 0.25q :key 38)
        \\    (note :at 0.5q :dur 0.25q :key 38 :vel 80)))
        \\
        \\(control :id glow-amt :type slider :min 0 :max 1 :value 0.5 :target glow-amt)
        \\; pacer's form, pass-through
        \\; pacer's compose-mode declarations, one per target this document drives —
        \\; a score is COMPOSE-CLEAN when it declares every one of them, and then it
        \\; loads through `pacer.wasm` with no host registry at all. A notes lane
        \\; drives a `(trigger …)`, which writes four components; a curve, a query
        \\; and a formula lane write one each — except `glow`, whose keyframes are
        \\; three-component vectors, so its target is arity 3. A value with more
        \\; components than its target is a pacer error (`value has 3 component(s);
        \\; target expects 1`), which is exactly what this example used to be.
        \\(target :name kick :arity 4)
        \\(target :name flash :arity 4)
        \\(target :name bass-vol :arity 1)
        \\(target :name glow :arity 3)
        \\(target :name hats :arity 1)
        \\(target :name pulse :arity 1)
        \\(target :name glow-amt :arity 1)
    ++ "\n";
    try testing.expectEqualStrings(golden, fx.text);
}

// ---------------------------------------------------------------------
// The anchored half: an inline dump prints after the anchor it pairs with
// ---------------------------------------------------------------------

/// A document arranged around a `.it`, with the module dumped inline and
/// conducting it — plan 02's own example, with an anchor that carries
/// its dump rather than pointing away at a file nobody can read here.
const anchored_it =
    \\(timeline :title "impulsos" :conductor song)
    \\
    \\(anchor :id song :kind it :file "impulse-04.it")
    \\(it/module :title "impulse 04"
    \\  (it/timing :speed 6 :tempo 125 :highlight [4 16])
    \\  (it/orders 0 1 end)
    \\  (it/pattern 0 :rows 8
    \\    (row 0 (ev 3 "C-5" :ins 2 :vol 64) (ev 5 :vol 40))
    \\    (row 4 (ev 3 off) (ev 5 :vol 12)))
    \\  (it/pattern 1 :rows 8))
    \\
    \\(cue :name "bar two" :at 1bar)
    \\
    \\(lane :name kick :kind notes :from song :channel 3)
    \\(lane :name bass-vol :kind curve :from song :channel 5 :column vol :range [0 1])
    \\
;

test "toSjon: an inline dump prints straight after its anchor, qualified" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var fx = try loaded(gpa, &schema, anchored_it);
    defer fx.deinit(gpa);

    const anchor_at = std.mem.indexOf(u8, fx.text, "(anchor :id song").?;
    const dump_at = std.mem.indexOf(u8, fx.text, "(it/module").?;
    const cue_at = std.mem.indexOf(u8, fx.text, "(cue :name").?;
    // The pairing is positional, so the print has to keep it: the dump
    // sits between its anchor and everything that follows.
    try testing.expect(anchor_at < dump_at);
    try testing.expect(dump_at < cue_at);
    // Qualified, which is what a reader needs to see which tier a form
    // belongs to inside a timeline document (plan 05, "The midi/ bridge").
    try testing.expect(std.mem.indexOf(u8, fx.text, "(it/pattern 0 :rows 8") != null);
}

test "toSjon: an anchored document round-trips, tier and all" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    try expectRoundTrip(gpa, &schema, anchored_it);
}

test "toSjon: an anchored document with a (midi/smf …) dump round-trips too" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    try expectRoundTrip(gpa, &schema,
        \\(timeline :conductor song)
        \\
        \\(anchor :id song :kind smf :file "drums.mid")
        \\(midi/smf :format 1 :division 480)
        \\(midi/mtrk
        \\  (sequence-name :at 0 :text "conductor")
        \\  (set-tempo :at 0 :us 500000)
        \\  (end-of-track :at 1920))
        \\(midi/mtrk
        \\  (note-on :at 0 :ch 10 :key 36 :vel 110)
        \\  (note-off :at 120 :ch 10 :key 36 :vel 0)
        \\  (end-of-track :at 1920))
        \\
        \\(lane :name kick :kind notes :from song :track 2 :ch 10)
        \\
    );
}

test "toSjon: a channel SET prints as `:ch [1 2]` and reads back as the same set" {
    // What a dump writes for a lane rendered on two channels and bound
    // back (`residue/reconcile.zig`, `bindLane`): `:ch [1 2]` loads,
    // prints as itself, loads again as the same set — and a single
    // channel written as a one-element vector prints as the number.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    try expectRoundTrip(gpa, &schema,
        \\(timeline :conductor song)
        \\
        \\(anchor :id song :kind smf :file "drums.mid")
        \\(midi/smf :format 1 :division 480)
        \\(midi/mtrk
        \\  (sequence-name :at 0 :text "conductor")
        \\  (set-tempo :at 0 :us 500000)
        \\  (end-of-track :at 1920))
        \\(midi/mtrk
        \\  (note-on :at 0 :ch 1 :key 36 :vel 110)
        \\  (note-off :at 120 :ch 1 :key 36 :vel 0)
        \\  (note-on :at 240 :ch 2 :key 38 :vel 90)
        \\  (note-off :at 360 :ch 2 :key 38 :vel 0)
        \\  (end-of-track :at 1920))
        \\
        \\(lane :name kit :kind notes :from song :track 2 :ch [1 2])
        \\(lane :name snare :kind notes :from song :track 2 :ch [2] :key 38)
        \\
    );

    var fx = try loaded(gpa, &schema,
        \\(timeline :conductor song)
        \\(anchor :id song :kind smf :file "drums.mid")
        \\(midi/smf :format 1 :division 480)
        \\(midi/mtrk
        \\  (set-tempo :at 0 :us 500000)
        \\  (end-of-track :at 0))
        \\(lane :name kit :kind notes :from song :track 1 :ch [2 1 16])
        \\(lane :name snare :kind notes :from song :track 1 :ch [2] :key 38)
        \\
    );
    defer fx.deinit(gpa);
    // Ascending, whatever order the author wrote; a one-element set is a
    // number.
    try testing.expect(std.mem.indexOf(u8, fx.text, ":track 1 :ch [1 2 16])") != null);
    try testing.expect(std.mem.indexOf(u8, fx.text, ":track 1 :ch 2 :key 38)") != null);
}

test "toSjon: the skeleton of an anchored document names the lanes rule 1 owes it" {
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    // The document as a `.it` dumps to it before reconciliation: an
    // anchor, its module, and no timeline content at all.
    var res = try fromSjon.fromSource(gpa, &schema,
        \\(timeline :conductor song)
        \\(anchor :id song :kind it :file "x.it")
        \\(it/module
        \\  (it/orders 0 end)
        \\  (it/pattern 0 :rows 4
        \\    (row 0 (ev 3 "C-5" :ins 1 :vol 64) (ev 5 :vol 0))
        \\    (row 2 (ev 3 off) (ev 5 :vol 64))))
    , null);
    defer res.deinit();
    try testing.expectEqual(@as(usize, 0), res.diags.items().len);

    var sk = try skeleton.derive(gpa, &res.doc, .{});
    defer sk.deinit();
    try testing.expectEqualStrings("song", sk.conductor.?);
    try testing.expectEqual(@as(usize, 2), sk.lanes.len);
    try testing.expectEqualStrings("ch3", sk.lanes[0].name);
    try testing.expectEqualStrings("ch5-vol", sk.lanes[1].name);
    try testing.expectEqualStrings(
        "; skeleton: derived, no residue found",
        skeleton.header_comment,
    );
}

test "toSjon.print: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails
    // with error.OutOfMemory and testing.allocator sees no leak; past
    // the last index it succeeds. Bounded by the number of allocations
    // the call makes, which the loop discovers.
    const gpa = testing.allocator;
    const source = try readExample(gpa);
    defer gpa.free(source);
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var res = try fromSjon.fromSource(gpa, &schema, source, null);
    defer res.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = print(failing.allocator(), &res.doc, &res.map, .{});
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            const text = try result;
            failing.allocator().free(text);
            break;
        }
    }
}
