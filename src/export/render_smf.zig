//! `renderSmf` — a native timeline as a Standard MIDI File (plan 08,
//! "Rendering to `.mid`").
//!
//! The DAW's view of a document. Track 0 is the conductor — `set-tempo`
//! from the tempo points (`:us` verbatim, `:qpm` → `round(60e6 / qpm)`),
//! `time-signature` from the meter points, a `marker` per cue and, with
//! `section_markers`, one per section start. Then one `MTrk` per native
//! lane, named by the lane, with a lane record describing what was
//! written there:
//!
//!   * `notes` → `note-on` / `note-off` pairs on the note's own `:ch`
//!     with its own `:off-vel`, at `k · PPQ / TPQ`, exact iff the
//!     division divides the tick and counted in `render_inexact`
//!     otherwise; clips already expanded by `time/derive.zig`;
//!   * `curve` → `control-change` on the lane's own `:cc`, or on
//!     `opts.cc` for a lane that names none, the value
//!     `round((v − lo) / (hi − lo) · 127)` under the lane's `:range`;
//!     one event per keyframe for `hold`, one event per `cc_rate` for a
//!     `linear` segment, and **every other easing as its keyframes
//!     only** — tempura never evaluates a named curve (plan 00's
//!     non-goal), so the DAW hears the steps and the essence restores
//!     the shape. Each such segment goes in the lane record;
//!   * `query`, `formula` → nothing at all, `residue_only`.
//!
//! **What the rendered events ARE.** A view (plan 04, "One home"): the
//! essence is the truth and these events are how a DAW hears it. The
//! lane record's hash is over exactly what this function wrote, at the
//! address it wrote it to, in tempura ticks — so a `dump` can tell
//! tempura's own rendering from a DAW's edit of it. This module therefore
//! never writes a record it did not also write the events for.
//!
//! A hash is over a `(track, ch)` PAIR (`residue/records.zig`,
//! `hashSmfLane`), and a lane's notes may name several channels. So a
//! lane writes **one record per channel it used**, all naming the same
//! track and the same lane: between them they cover every channel of the
//! track, which is every event this renderer put there, and
//! `reconcile`'s "any record of this lane is stale ⇒ the lane binds"
//! rule then means a DAW edit to any of the lane's channels is caught.
//! A lane that placed nothing still gets one record, at channel 0, so
//! that its emptiness is hashed too.
//!
//! **Into an anchor.** With `base`, the anchor's own tracks are kept and
//! the lanes' tracks are APPENDED, so `build` of a dumped `.mid` with an
//! added native lane is the original file plus tracks. A bound lane is
//! the anchor's own content and is not rendered again. A format 0 anchor
//! has one track by definition: appending promotes it to format 1 with
//! `render_format_promoted`, unless `opts.format0` puts everything on the
//! one track instead (plan 05's writer option, decided HERE so the lane
//! records' addresses describe the file that is written).
//!
//! **Onto the track a dump left empty.** A dump of a file this renderer
//! wrote CONSUMES each restored lane's events (plan 04, rule 2;
//! `residue/reconcile.zig`, "The consumption") and keeps the track, so
//! the tier's track numbers hold: what is left is a track holding
//! nothing but the lane's own `sequence-name`. Such a track is the
//! lane's, and the lane renders ONTO it rather than beside it — the
//! first unclaimed one of its name, in file order — so a document built,
//! dumped and built again has one track per lane and the same track
//! numbers each time, instead of gaining an empty named track per
//! rebuild. A base track that holds anything else is the anchor's own
//! and is never rendered onto.
//!
//! **Three things this layer cannot know.**
//!
//!   1. A native curve lane's controller number, when the lane names
//!      none. `:cc` on a native curve lane is the controller it renders
//!      onto (plan 08; `doc/fromSjon.zig` reads it into `Lane.cc`), and
//!      a lane without one takes `opts.cc` (`--cc`). A curve with neither
//!      is `render_cc_missing`, its content left to the essence — as is a
//!      lane whose `:cc` is a 14-bit pair, which this renderer does not
//!      write and `--cc` does not stand in for.
//!   2. A note with no `:off-vel` has no release velocity to write, so
//!      it gets 64 — the value every sequencer writes for a note off
//!      with nothing to say. A note that HAS one keeps it.
//!
//! Both are LOSSES OF THE VIEW and none of the document: the essence
//! carries the lane verbatim and `dump` restores it.

const std = @import("std");

const Diag = @import("../Diag.zig");
const Doc = @import("../doc/Value.zig");
const Grid = @import("../time/Grid.zig");
const derive = @import("../time/derive.zig");
const Sequence = @import("../smf/Sequence.zig");
const records = @import("../residue/records.zig");
const quantize = @import("quantize.zig");
const tempo = @import("tempo.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Rendering can only fail the way any allocation fails. Everything a
/// DOCUMENT cannot say in a `.mid` is a diagnostic on the returned value.
pub const Error = error{OutOfMemory};

/// A 32nd note in tempura ticks — the default `--cc-rate`.
pub const default_cc_rate: i64 = @divExact(Grid.TPQ, 8);

/// The default division, plan 08's `--ppq`.
pub const default_ppq: u15 = 960;

/// The release velocity every rendered note off carries (see the header).
pub const off_velocity: u7 = 64;

pub const Options = struct {
    /// `--ppq`. Ignored when `base` is given: an anchor's events are
    /// already on its own division and rescaling them is the writer's
    /// `--ppq`, not the renderer's.
    ppq: u15 = default_ppq,
    /// `--cc`: which controller a native curve lane WITHOUT its own `:cc`
    /// renders onto (`Lane.cc` wins when the lane names one).
    cc: ?u7 = null,
    /// `--cc-rate`: how often a `linear` segment is sampled.
    cc_rate: i64 = default_cc_rate,
    /// `--section-markers`: one `marker` per section start as well.
    section_markers: bool = false,
    /// `--format 0`: everything on the one track, rather than a track
    /// per lane.
    format0: bool = false,
};

/// A rendered sequence, the records that describe it, and the report.
///
/// `arena` owns every record's name and segments; `seq` owns its own
/// pool, as every `Sequence` does.
pub const Result = struct {
    seq: Sequence.Sequence,
    /// One per rendered native lane, in document order.
    lanes: []const records.LaneRecord,
    /// The file's whole timing context, hashed — present exactly when
    /// the DOCUMENT conducts (plan 04: a conducted document's conductor
    /// is the anchor's own and there is nothing to record).
    conductor: ?records.ConductorRecord,
    diags: Diag.List,
    arena: std.heap.ArenaAllocator,

    /// Frees the sequence (its own pool), the records' names and segments
    /// and the report, in one call; the value is spent.
    pub fn deinit(self: *Result) void {
        self.diags.deinit();
        self.seq.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Render `doc` into a `Sequence`, into `base` when there is one.
pub fn renderSmf(
    gpa: Allocator,
    doc: *const Doc.Doc,
    derived: *const derive.Derived,
    base: ?*const Sequence.Sequence,
    opts: Options,
) Error!Result {
    doc.invariants();
    derived.invariants();
    // The read side of the sequence's contract: an anchor's events are
    // copied pool run and all from here on (`Builder.copyEvent`).
    if (base) |b| b.invariants();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diags: Diag.List = .init(gpa);
    errdefer diags.deinit();

    var r: Render = .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .doc = doc,
        .derived = derived,
        .base = base,
        .opts = opts,
        .diags = &diags,
        .ppq = if (base) |b| b.division.pulsesPerQuarter() else opts.ppq,
    };

    var seq = try r.run();
    errdefer seq.deinit();

    // The hashes come LAST and from the sequence itself: a record says
    // "these are the events tempura wrote at this address", and the only
    // way to mean it is to hash what was written.
    for (r.lanes.items) |*rec| {
        const address = rec.address.smf;
        rec.hash = records.hashSmfLane(&seq, address.track - 1, address.ch.first(), r.ppq);
    }
    const conductor: ?records.ConductorRecord = if (doc.conductor == null)
        .{ .hash = records.hashSmfConductor(&seq) }
    else
        null;

    return .{
        .seq = seq,
        .lanes = r.lanes.items,
        .conductor = conductor,
        .diags = diags,
        .arena = arena,
    };
}

// ---------------------------------------------------------------------
// The render
// ---------------------------------------------------------------------

const Render = struct {
    gpa: Allocator,
    /// The result's arena: every record's name and segments.
    arena: Allocator,
    doc: *const Doc.Doc,
    derived: *const derive.Derived,
    base: ?*const Sequence.Sequence,
    opts: Options,
    diags: *Diag.List,
    ppq: u15,
    lanes: std.ArrayList(records.LaneRecord) = .empty,

    fn run(self: *Render) Error!Sequence.Sequence {
        var b: Sequence.Builder = .init(self.gpa);
        errdefer b.deinit();
        b.division = .{ .ppq = self.ppq };

        // Which lanes get a track of their own, decided before any track
        // exists: the format 0 promotion depends on the answer. A lane
        // whose track a dump left empty for it (the header, "Onto the
        // track a dump left empty") is not a new track.
        var renderable: std.ArrayList(usize) = .empty;
        defer renderable.deinit(self.gpa);
        var ghosts: std.ArrayList(?u32) = .empty;
        defer ghosts.deinit(self.gpa);
        for (self.doc.lanes, 0..) |*lane, i| {
            if (!try self.renders(lane)) continue;
            try renderable.append(self.gpa, i);
            try ghosts.append(self.gpa, self.ghostTrack(lane.name, ghosts.items));
        }
        var placed_notes: std.ArrayList(usize) = .empty;
        defer placed_notes.deinit(self.gpa);
        try self.collectPlaced(&placed_notes);
        var new_tracks: usize = 0;
        for (ghosts.items) |g| {
            if (g == null) new_tracks += 1;
        }
        new_tracks += placed_notes.items.len;

        b.format = try self.formatFor(new_tracks);

        // Track 0 — the conductor track, and in a format 0 file the only
        // one. A base's tracks come across verbatim; the events this
        // function adds to track 0 go BEFORE them, which is where a
        // stable sort by tick leaves them and where the residue's own
        // payloads will sit (plan 04, "The SMF carrier"). A track a lane
        // is about to render onto loses its `end-of-track` on the way:
        // the writer places one after the last event, and the one the
        // dump left would sit in the middle (`end_of_track_early`).
        const track0 = try b.addTrack();
        try self.conductorTrack(&b, track0);
        if (self.base) |src| {
            if (src.tracks.len > 0) {
                for (src.tracks[0].events) |e| try b.copyEvent(src, e, track0);
            }
            var ti: usize = 1;
            while (ti < src.tracks.len) : (ti += 1) {
                const track = try b.addTrack();
                const claimed = std.mem.indexOfScalar(?u32, ghosts.items, track) != null;
                for (src.tracks[ti].events) |e| {
                    if (claimed and e.kind == .end_of_track) continue;
                    try b.copyEvent(src, e, track);
                }
            }
            for (src.foreign) |chunk| {
                try b.addForeign(chunk.tag, try b.addBytes(src.bytesOf(chunk.bytes)));
            }
        }

        try self.renderDeclared(&b, track0, renderable.items, ghosts.items);
        try self.renderPlaced(&b, track0, placed_notes.items);

        return b.finish();
    }

    /// Placement lanes follow the declared ones: a placed NOTES lane is a
    /// track of its own, and every other kind rides in the residue.
    fn collectPlaced(self: *Render, placed_notes: *std.ArrayList(usize)) Error!void {
        for (self.derived.lanes[self.doc.lanes.len..], self.doc.lanes.len..) |*lane, i| {
            switch (lane.kind) {
                .notes => try placed_notes.append(self.gpa, i),
                .curve, .events => try self.placedResidue(lane),
                .query, .formula => {},
            }
        }
    }

    /// The declared lanes, each onto its own track (or the one track).
    fn renderDeclared(
        self: *Render,
        b: *Sequence.Builder,
        track0: u32,
        renderable: []const usize,
        ghosts: []const ?u32,
    ) Error!void {
        for (renderable, ghosts) |i, ghost| {
            const lane = &self.doc.lanes[i];
            const at: u32 = if (self.opts.format0) track0 else ghost orelse
                @intCast(b.tracks.items.len);
            const track = try self.claimTrack(b, lane, at, ghost != null) orelse continue;
            switch (lane.kind) {
                .notes => try self.notesLane(b, track, lane, &self.derived.lanes[i]),
                .curve => try self.curveLane(b, track, lane, &self.derived.lanes[i]),
                // `renders` refused the lane, so none of these is in the
                // list; an `events` lane is the newest refusal.
                .query, .formula, .events => {},
            }
        }
    }

    /// A placed phrase's notes are music: they render exactly as a
    /// declared native notes lane does, on a track named for the bind.
    fn renderPlaced(
        self: *Render,
        b: *Sequence.Builder,
        track0: u32,
        placed_notes: []const usize,
    ) Error!void {
        for (placed_notes) |i| {
            const index = &self.derived.lanes[i];
            var lane: Doc.Lane = .{
                .name = index.name,
                .kind = .notes,
                .target = index.target,
                .range = null,
                .binding = null,
                .notes = &.{},
                .keyframes = &.{},
                .clips = &.{},
                .query_src = null,
                .expr_src = null,
                .span = self.placedSpan(index),
            };
            const at: u32 = if (self.opts.format0) track0 else @intCast(b.tracks.items.len);
            const track = try self.claimTrack(b, &lane, at, false) orelse continue;
            try self.notesLane(b, track, &lane, index);
        }
    }

    /// The track a lane renders onto: `at`, which is the one-track
    /// file's only track, the base track a dump left empty for it
    /// (`existing`), or the next new one — added here with the lane's
    /// name. Null, diagnosed, when its 1-based number does not fit the
    /// u16 a lane record's address holds: a base of 65 535 tracks leaves
    /// none, and the lane rides in the residue alone, as an IT lane with
    /// no channel left does.
    fn claimTrack(
        self: *Render,
        b: *Sequence.Builder,
        lane: *const Doc.Lane,
        at: u32,
        existing: bool,
    ) Error!?Track {
        const number = std.math.cast(u16, @as(u64, at) + 1) orelse {
            try self.diags.add(
                .render_channels_exhausted,
                .warning,
                lane.span,
                "the lane '{s}' needs a track and a lane record numbers its track in 16 bits; " ++
                    "this file has {d} already, so its content rides in the residue alone",
                .{ lane.name, b.tracks.items.len },
            );
            return null;
        };
        if (!self.opts.format0 and !existing) {
            const t = try b.addTrack();
            try b.addEvent(t, 0, .sequence_name, .{ .bytes = try b.addBytes(lane.name) });
        }
        return .{ .index = at, .number = number };
    }

    /// The base track a dump left empty for `name` — one whose every
    /// event is either the one `sequence-name` spelling `name` or an
    /// `end-of-track` — as the BUILDER will number it (a base's track
    /// `ti` becomes track `ti`, because track 0 is merged and the rest
    /// are added in order). The first such track in file order that no
    /// earlier lane has claimed, or null.
    fn ghostTrack(self: *Render, name: []const u8, claimed: []const ?u32) ?u32 {
        const src = self.base orelse return null;
        var ti: usize = 1;
        while (ti < src.tracks.len) : (ti += 1) {
            const t: u32 = @intCast(ti);
            if (std.mem.indexOfScalar(?u32, claimed, t) != null) continue;
            var named = false;
            var other = false;
            for (src.tracks[ti].events) |e| switch (e.kind) {
                .sequence_name => {
                    if (named or !std.mem.eql(u8, src.bytesOf(e.payload.bytes), name)) {
                        other = true;
                    } else named = true;
                },
                .end_of_track => {},
                else => other = true,
            };
            if (named and !other) return t;
        }
        return null;
    }

    /// The span a placement lane's diagnostic points at: the `(bind …)`
    /// that placed it.
    fn placedSpan(self: *const Render, lane: *const derive.LaneIndex) Diag.Span {
        switch (lane.owner) {
            .placed => |p| {
                if (p.place < self.doc.places.len and
                    p.bind < self.doc.places[p.place].binds.len)
                {
                    return self.doc.places[p.place].binds[p.bind].span;
                }
            },
            .lane => {},
        }
        return .{ .start = 0, .end = 0 };
    }

    /// A placement lane a `.mid` cannot carry: a curve (no controller is
    /// named for a phrase lane) and events (a file holds no points) are
    /// `residue_only`, and the message names the placed lane.
    fn placedResidue(self: *Render, lane: *const derive.LaneIndex) Error!void {
        const what: []const u8 = switch (lane.kind) {
            .curve => "curve automation is not a phrase lane's to render",
            .events => "point events are not a file's",
            else => return,
        };
        try self.diags.add(
            .residue_only,
            .warning,
            self.placedSpan(lane),
            "the placed {t} lane '{s}' rides in the residue alone: {s}",
            .{ lane.kind, lane.name, what },
        );
    }

    /// Whether this lane becomes native events, and the diagnostic for
    /// every lane that does not.
    fn renders(self: *Render, lane: *const Doc.Lane) Error!bool {
        // Bound content has one home and it is the anchor's own tracks
        // (plan 04, "One home"): rendering it again would write the
        // file's music twice.
        if (lane.binding != null) return false;
        switch (lane.kind) {
            .notes => return true,
            .curve => {
                if (self.controllerOf(lane) != null) return true;
                if (lane.cc) |c| {
                    // Named, and not one 7-bit controller: the surfaces a
                    // bound lane may READ are not all ones this renderer
                    // writes, and `--cc` is no substitute for what the
                    // author named.
                    const what: []const u8 = switch (c) {
                        .cc => "a controller",
                        .cc14 => "a 14-bit controller pair",
                        .bend => "the pitch bend",
                        .pressure => "the channel pressure",
                        .velocity => "note velocities",
                    };
                    try self.diags.add(
                        .render_cc_missing,
                        .warning,
                        lane.span,
                        "the curve lane '{s}' names {s} as its :cc, and this renderer writes " ++
                            "one 7-bit controller; its keyframes ride in the residue alone and " ++
                            "no DAW will hear them",
                        .{ lane.name, what },
                    );
                    return false;
                }
                try self.diags.add(
                    .render_cc_missing,
                    .warning,
                    lane.span,
                    "the curve lane '{s}' has no controller to render onto (:cc on the lane, or " ++
                        "--cc), so its keyframes ride in the residue alone and no DAW will hear " ++
                        "them",
                    .{lane.name},
                );
                return false;
            },
            .query, .formula => {
                try self.diags.add(
                    .residue_only,
                    .warning,
                    lane.span,
                    "the {t} lane '{s}' is computed, and a .mid holds no query or formula: it " ++
                        "rides in the residue alone",
                    .{ lane.kind, lane.name },
                );
                return false;
            },
            .events => {
                try self.diags.add(
                    .residue_only,
                    .warning,
                    lane.span,
                    "the events lane '{s}' writes point events through a (place …) bind, and a " ++
                        ".mid holds no events: it rides in the residue alone",
                    .{lane.name},
                );
                return false;
            },
        }
    }

    /// The header's `format`, and the promotion a format 0 anchor needs.
    fn formatFor(self: *Render, new_tracks: usize) Error!u8 {
        const src = self.base orelse return if (self.opts.format0) 0 else 1;
        if (src.format != 0 or new_tracks == 0 or self.opts.format0) return src.format;
        try self.diags.add(
            .render_format_promoted,
            .warning,
            .{ .start = 0, .end = 0 },
            "this anchor is a format 0 file and a format 0 file has one track; the {d} lane " ++
                "track(s) rendered into it promote it to format 1",
            .{new_tracks},
        );
        return 1;
    }

    // ---- the conductor ----

    /// `set-tempo`, `time-signature` and the markers — but only for a
    /// document that conducts ITSELF. A `:conductor` names the anchor as
    /// the owner of time (plan 03), and its tempo, meter and markers are
    /// already in the file this renders into; writing them again would
    /// be the same map, said twice, in a file that has one.
    fn conductorTrack(self: *Render, b: *Sequence.Builder, track: u32) Error!void {
        if (self.doc.conductor != null) return;

        var off_grid: usize = 0;
        // The MAP's meters and tempo segments, never the raw points: the
        // map is the one owner of which points count (`TimeMap.meterOk`
        // and its ordering rules), and a point it refused is not part of
        // the piece.
        for (self.derived.map.meters) |m| {
            const at = self.pulse(m.tick, &off_grid);
            try b.addEvent(track, at, .time_signature, .{ .time_sig = .{
                .nn = m.n,
                .dd = std.math.log2_int(u8, m.d),
                .cc = 24,
                .bb = 8,
            } });
        }
        try self.tempoEvents(b, track, &off_grid);
        if (self.opts.section_markers) {
            for (self.derived.sections) |s| {
                const at = self.pulse(s.at, &off_grid);
                try b.addEvent(track, at, .marker, .{ .bytes = try b.addBytes(s.name) });
            }
        }
        for (self.derived.cues) |c| {
            const at = self.pulse(c.at, &off_grid);
            try b.addEvent(track, at, .marker, .{ .bytes = try b.addBytes(c.name) });
        }
        if (off_grid > 0) try self.rounded("the conductor track", off_grid);
    }

    /// One `set-tempo` per segment of the map (`tempo.zig`), clamped to
    /// the 24 bits the event holds, with `tempo_inexact` when that moved
    /// it.
    fn tempoEvents(self: *Render, b: *Sequence.Builder, track: u32, off_grid: *usize) Error!void {
        var walk: tempo.Walk = .init(&self.derived.map, self.doc.tempo);
        // Bounded by the map's segments.
        while (walk.next()) |kept| {
            const t = setTempo(kept.us);
            if (t.clamped) try self.diags.add(
                .tempo_inexact,
                .warning,
                kept.span,
                "a set-tempo holds 1..{d} microseconds a quarter note (24 bits) and this point " ++
                    "is {d} quarter notes per minute; it was written as {d} and the residue " ++
                    "keeps the tempo the document states",
                .{ Sequence.max_tempo_us, kept.qpm, t.us },
            );
            try b.addEvent(track, self.pulse(kept.tick, off_grid), .set_tempo, .{ .tempo = t.us });
        }
    }

    // ---- a notes lane ----

    fn notesLane(
        self: *Render,
        b: *Sequence.Builder,
        track: Track,
        lane: *const Doc.Lane,
        index: *const derive.LaneIndex,
    ) Error!void {
        var pairs: std.ArrayList(NoteEvent) = .empty;
        defer pairs.deinit(self.gpa);
        var off_grid: usize = 0;
        // Which channels this lane wrote to — one lane record each, so
        // that every event on the track is inside some hash.
        var used: [16]bool = @splat(false);

        for (index.onsets, 0..) |o, i| {
            const on = self.pulse(o.tick, &off_grid);
            const off = self.pulse(o.tick +| @max(o.dur, 0), &off_grid);
            used[o.ch] = true;
            try pairs.append(self.gpa, .{
                .at = on,
                .off = false,
                .ch = o.ch,
                .key = o.key,
                .vel = o.vel,
                .seq = @intCast(i),
            });
            // A zero-length note still ends: one pulse later would move
            // it, so the off sits on the on's own tick and the writer's
            // stable sort puts it after — which is the only reading a
            // sequencer has for a note that starts and stops at once.
            try pairs.append(self.gpa, .{
                .at = @max(off, on),
                .off = true,
                .ch = o.ch,
                .key = o.key,
                .vel = o.off_vel orelse off_velocity,
                .seq = @intCast(i),
            });
        }
        std.mem.sort(NoteEvent, pairs.items, {}, noteBefore);
        for (pairs.items) |e| try b.addEvent(
            track.index,
            e.at,
            if (e.off) .note_off else .note_on,
            .{ .note = .{ .ch = e.ch, .key = e.key, .vel = e.vel } },
        );
        if (off_grid > 0) try self.rounded(lane.name, off_grid);

        var any = false;
        for (used, 0..) |touched, ch| {
            if (!touched) continue;
            any = true;
            try self.noteRecord(lane, track, @intCast(ch));
        }
        // A lane that placed nothing is still a lane, and its emptiness
        // is worth hashing: one record, at channel 0.
        if (!any) try self.noteRecord(lane, track, 0);
    }

    fn noteRecord(self: *Render, lane: *const Doc.Lane, track: Track, ch: u4) Error!void {
        try self.lanes.append(self.arena, .{
            .lane = try self.arena.dupe(u8, lane.name),
            .address = .{ .smf = .{
                .track = track.number,
                .ch = .single(ch),
                .key = null,
                .curve = null,
            } },
            .hash = @splat(0),
        });
    }

    // ---- a curve lane ----

    /// The 7-bit controller a native curve lane renders onto: its own
    /// `:cc` when that is one number, else `opts.cc`, else none.
    fn controllerOf(self: *const Render, lane: *const Doc.Lane) ?u7 {
        if (lane.cc) |c| return switch (c) {
            .cc => |n| n,
            else => null,
        };
        return self.opts.cc;
    }

    fn curveLane(
        self: *Render,
        b: *Sequence.Builder,
        track: Track,
        lane: *const Doc.Lane,
        index: *const derive.LaneIndex,
    ) Error!void {
        const num = self.controllerOf(lane).?;
        const range = lane.range orelse [2]f32{ 0, 1 };
        const rate = @max(self.opts.cc_rate, 1);

        var steps_only: std.ArrayList(records.Segment) = .empty;
        var off_grid: usize = 0;
        var coarse: usize = 0;

        for (index.steps, 0..) |step, i| {
            if (i > 0) {
                const prev = index.steps[i - 1];
                // pacer's semantics: a keyframe's `:ease` shapes the
                // segment ENDING at it (plan 02). `hold` is exactly the
                // stair two events make, `linear` is sampled, and every
                // other easing is the two endpoints and a note in the
                // record — tempura does not evaluate a named curve.
                if (std.mem.eql(u8, step.ease_src, "linear")) {
                    const ramp_rate = rampRate(step.tick - prev.tick, rate);
                    if (ramp_rate > rate) coarse += 1;
                    try self.ramp(b, track.index, num, range, prev, step, ramp_rate, &off_grid);
                } else if (!std.mem.eql(u8, step.ease_src, "hold")) {
                    try steps_only.append(self.arena, .{
                        .at = step.tick,
                        .ease = try self.arena.dupe(u8, step.ease_src),
                    });
                }
            }
            try b.addEvent(track.index, self.pulse(step.tick, &off_grid), .control_change, .{
                .control = .{ .ch = 0, .num = num, .val = value7(step.value[0], range) },
            });
        }
        if (off_grid > 0) try self.rounded(lane.name, off_grid);
        if (coarse > 0) try self.diags.add(
            .render_inexact,
            .warning,
            lane.span,
            "{d} linear segment(s) of '{s}' are longer than {d} samples at --cc-rate {d}; each " ++
                "was sampled {d} times, evenly, instead",
            .{ coarse, lane.name, max_ramp_samples, rate, max_ramp_samples },
        );

        try self.lanes.append(self.arena, .{
            .lane = try self.arena.dupe(u8, lane.name),
            .address = .{ .smf = .{
                .track = track.number,
                .ch = .single(0),
                .key = null,
                .curve = .{ .cc = num },
            } },
            .hash = @splat(0),
            .steps_only = steps_only.items,
        });
    }

    /// One `linear` segment, sampled every `rate` ticks strictly between
    /// its endpoints. The line is computed in ticks (exact integers) and
    /// f64, and rounded ONCE, at the controller byte.
    fn ramp(
        self: *Render,
        b: *Sequence.Builder,
        track: u32,
        num: u7,
        range: [2]f32,
        from: derive.Step,
        to: derive.Step,
        rate: i64,
        off_grid: *usize,
    ) Error!void {
        const span = to.tick - from.tick;
        if (span <= 0) return;
        const v0: f64 = from.value[0];
        const v1: f64 = to.value[0];

        // Saturating, so a rate near i64's ceiling (`--cc-rate` is the
        // caller's number) ends the segment instead of wrapping past it.
        var at = from.tick +| rate;
        // Bounded by `max_ramp_samples`: `rampRate` chose `rate` so that
        // the span holds no more samples than that.
        while (at < to.tick) : (at +|= rate) {
            const u = @as(f64, @floatFromInt(at - from.tick)) / @as(f64, @floatFromInt(span));
            const v = v0 + (v1 - v0) * u;
            try b.addEvent(track, self.pulse(at, off_grid), .control_change, .{
                .control = .{ .ch = 0, .num = num, .val = value7(v, range) },
            });
        }
    }

    // ---- shared ----

    /// A tempura tick as an SMF pulse, counting the ones that do not
    /// land.
    fn pulse(self: *Render, tick: i64, off_grid: *usize) i64 {
        const p = toPulse(tick, self.ppq);
        if (!p.exact) off_grid.* += 1;
        return p.at;
    }

    fn rounded(self: *Render, what: []const u8, n: usize) Error!void {
        try self.diags.add(
            .render_inexact,
            .warning,
            .{ .start = 0, .end = 0 },
            "{d} position(s) of '{s}' do not land on division {d} and were written to the " ++
                "nearest pulse",
            .{ n, what, self.ppq },
        );
    }
};

/// The track a lane renders onto: its index in the builder, and the
/// 1-based number a lane record's address spells, which `claimTrack`
/// has already checked fits.
const Track = struct { index: u32, number: u16 };

/// The most samples one `linear` segment gets: 65 536, which at the
/// default `--cc-rate` of a 32nd note is 2048 bars of `[4 4]`. A segment
/// longer than that is sampled this many times, evenly, and said so —
/// otherwise a keyframe near the grid's ceiling would ask for a billion
/// events and the render would allocate without bound.
const max_ramp_samples: i64 = 1 << 16;

/// How often a `linear` segment of `span` ticks is sampled: every `rate`
/// ticks (`--cc-rate`, at least 1), or — when that would be more than
/// `max_ramp_samples` — every `⌈span / max_ramp_samples⌉`.
fn rampRate(span: i64, rate: i64) i64 {
    std.debug.assert(rate >= 1);
    if (span <= 0) return rate;
    // `span - 1` cannot wrap: `span` is positive.
    return @max(rate, @divFloor(span - 1, max_ramp_samples) + 1);
}

/// One end of a rendered note, before the pairs are ordered.
const NoteEvent = struct { at: i64, off: bool, ch: u4, key: u7, vel: u7, seq: u32 };

/// Offs before ons at one pulse, then the onset's own order — so a
/// re-struck key is released before it sounds again, which is what keeps
/// a rendering free of the `note_retrigger` a reader would otherwise
/// report about it.
fn noteBefore(_: void, x: NoteEvent, y: NoteEvent) bool {
    if (x.at != y.at) return x.at < y.at;
    if (x.off != y.off) return x.off;
    return x.seq < y.seq;
}

/// One tempura tick on an SMF division: `k · PPQ / TPQ`, exact when the
/// division divides it and the NEAREST pulse otherwise, ties to the even
/// one — `Grid.smfToTicks`'s rule, read the other way round.
///
/// The product runs in `i128`: a tick at the grid ceiling times a 15-bit
/// division is past `i64`, and a renderer must answer rather than wrap.
fn toPulse(tick: i64, ppq: u15) struct { at: i64, exact: bool } {
    if (ppq == 0) return .{ .at = 0, .exact = false };
    const num: i128 = @as(i128, tick) * @as(i128, ppq);
    const den: i128 = Grid.TPQ;

    const whole = @divFloor(num, den);
    const rem = num - whole * den;
    if (rem == 0) return .{ .at = @intCast(whole), .exact = true };

    const twice = 2 * rem;
    const up = if (twice > den)
        true
    else if (twice < den)
        false
    else
        @rem(whole, 2) != 0;
    return .{ .at = @intCast(if (up) whole + 1 else whole), .exact = false };
}

/// A tempo segment's microseconds per quarter note as a `set-tempo`
/// says them: rounded to a whole microsecond — plan 08's `:us` verbatim
/// and `round(60e6 / qpm)`, since a segment's `us` IS the point's `:us`
/// or `60e6 / qpm` — and clamped to 1..`Sequence.max_tempo_us`, the 24
/// bits the event holds. `clamped` when that moved it: `:qpm 2` is
/// 30 000 000 µs, which three bytes would have truncated to about 4.5
/// quarter notes a minute with no word said.
fn setTempo(us: f64) struct { us: u32, clamped: bool } {
    const rounded = @round(us);
    if (!(rounded >= 1)) return .{ .us = 1, .clamped = true };
    const ceiling: f64 = @floatFromInt(Sequence.max_tempo_us);
    if (rounded > ceiling) return .{ .us = Sequence.max_tempo_us, .clamped = true };
    return .{ .us = @intFromFloat(rounded), .clamped = false };
}

/// A curve value as a 7-bit controller value under `range`: the shared
/// quantizer (`quantize.zig`) at a top of 127, which it never answers
/// past — so the narrowing to u7 holds by construction.
fn value7(v: f64, range: [2]f32) u7 {
    return @intCast(quantize.quantize(v, range, 127));
}

// ---------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------

const Schema = @import("../Schema.zig");
const fromSjon = @import("../doc/fromSjon.zig");
const smf = @import("../smf/smf.zig");
const test_support = @import("test_support.zig");

const q: i64 = Grid.TPQ;

/// A document and its derivation, from source.
const Fixture = struct {
    doc: Doc.Doc,
    derived: derive.Derived,

    fn deinit(self: *Fixture) void {
        self.derived.deinit();
        self.doc.deinit();
    }
};

fn load(gpa: Allocator, source: [:0]const u8) !Fixture {
    var schema = try Schema.load(gpa);
    defer schema.deinit();

    var loaded = try fromSjon.fromSource(gpa, &schema, source, null);
    errdefer loaded.doc.deinit();
    defer {
        loaded.map.deinit();
        loaded.diags.deinit();
    }
    if (loaded.diags.hasErrors()) {
        for (loaded.diags.items()) |d| std.debug.print(
            "fixture: {t}: {s}\n",
            .{ d.code, d.message },
        );
        return error.FixtureDoesNotLoad;
    }
    var d = loaded.doc;
    errdefer d.deinit();
    const derived = try derive.derive(gpa, &d);
    return .{ .doc = d, .derived = derived };
}

/// The events of one track, by kind.
fn countKind(seq: *const Sequence.Sequence, track: usize, kind: Sequence.Kind) usize {
    var n: usize = 0;
    for (seq.tracks[track].events) |e| {
        if (e.kind == kind) n += 1;
    }
    return n;
}

test "toPulse: exact when the division divides the tick, nearest otherwise" {
    // 46 126 080 / 960 = 48 048 tempura ticks to the pulse.
    try testing.expectEqual(@as(i64, 960), toPulse(q, 960).at);
    try testing.expect(toPulse(q, 960).exact);
    try testing.expectEqual(@as(i64, 0), toPulse(1, 960).at);
    try testing.expect(!toPulse(1, 960).exact);
    // Half a pulse: the tie goes to the even neighbour, which is 0.
    try testing.expectEqual(@as(i64, 0), toPulse(24_024, 960).at);
    try testing.expect(!toPulse(24_024, 960).exact);
    // And the next half-pulse up rounds to 2, the even one again.
    try testing.expectEqual(@as(i64, 2), toPulse(48_048 + 24_024, 960).at);
}

test "setTempo: whole microseconds, clamped to the 24 bits a set-tempo holds" {
    try testing.expectEqual(@as(u32, 400_000), setTempo(400_000).us);
    try testing.expect(!setTempo(400_000).clamped);
    // `:qpm 125` is 480 000 µs exactly.
    try testing.expectEqual(@as(u32, 480_000), setTempo(60_000_000.0 / 125.0).us);
    // 60e6 / 130 = 461538.46…, which rounds to the nearest microsecond.
    try testing.expectEqual(@as(u32, 461_538), setTempo(60_000_000.0 / 130.0).us);
    // `:qpm 2` is 30 000 000 µs: past 24 bits, so the ceiling, said.
    const slow = setTempo(60_000_000.0 / 2.0);
    try testing.expectEqual(@as(u32, 0xFF_FFFF), slow.us);
    try testing.expect(slow.clamped);
    // Faster than a microsecond a quarter: the floor, said.
    try testing.expectEqual(@as(u32, 1), setTempo(0.25).us);
    try testing.expect(setTempo(0.25).clamped);
}

test "renderSmf: a :qpm 2 tempo is clamped to the set-tempo's 24 bits and tempo_inexact" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 2)
        \\(meter-point :at 0bar :sig [4 4])
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 1), out.diags.count(.tempo_inexact));
    const tempo_event = out.seq.tracks[0].events[1];
    try testing.expectEqual(Sequence.Kind.set_tempo, tempo_event.kind);
    try testing.expectEqual(Sequence.max_tempo_us, tempo_event.payload.tempo);

    // What the renderer clamped, the writer has nothing more to say about.
    var file = try smf.write(gpa, &out.seq, .{});
    defer file.deinit();
    try testing.expectEqual(@as(usize, 0), file.diags.count(.tempo_inexact));
}

test "renderSmf: a tempo point the map refused is not written" {
    // A `:qpm -5` names no tempo: the map drops it (and supplies 120 QPM
    // at tick 0), and the conductor is the map's, so neither the refused
    // point nor its old 500 000 µs stand-in is written for it.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var loaded = try fromSjon.fromSource(gpa, &schema,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :qpm 125)
        \\(tempo-point :at 1q :qpm -5)
        \\(tempo-point :at 2q :qpm 150)
        \\(meter-point :at 0bar :sig [4 4])
    , null);
    defer loaded.deinit();
    try testing.expect(loaded.diags.hasErrors());
    var derived = try derive.derive(gpa, &loaded.doc);
    defer derived.deinit();

    var out = try renderSmf(gpa, &loaded.doc, &derived, null, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 0, .set_tempo));
    for (out.seq.tracks[0].events) |e| {
        if (e.kind == .set_tempo) try testing.expect(e.payload.tempo != 500_000);
    }
}

test "renderSmf: a meter the map refused is not a time signature" {
    // `[4 128]` passed the old power-of-two test and is no meter the map
    // (or `TimeMap.meterOk`) admits; `[65 4]` neither. The map supplies
    // `[4 4]` at 0 for the first, and the second is dropped.
    const gpa = testing.allocator;
    var schema = try Schema.load(gpa);
    defer schema.deinit();
    var loaded = try fromSjon.fromSource(gpa, &schema,
        \\(timeline :length 2bar)
        \\(tempo-point :at 0q :qpm 120)
        \\(meter-point :at 0bar :sig [4 128])
        \\(meter-point :at 1bar :sig [65 4])
    , null);
    defer loaded.deinit();
    var derived = try derive.derive(gpa, &loaded.doc);
    defer derived.deinit();

    var out = try renderSmf(gpa, &loaded.doc, &derived, null, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 0, .time_signature));
    for (out.seq.tracks[0].events) |e| {
        if (e.kind != .time_signature) continue;
        try testing.expectEqual(@as(u8, 4), e.payload.time_sig.nn);
        try testing.expectEqual(@as(u8, 2), e.payload.time_sig.dd);
    }
}

test "renderSmf: the conductor track carries the tempo, the meter and a marker per cue" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 2bar)
        \\(tempo-point :at 0q :qpm 125)
        \\(meter-point :at 0bar :sig [4 4])
        \\(section :name intro :at 0bar :dur 1bar)
        \\(cue :name "the drop" :at 1bar)
        \\(lane :name kick :kind notes
        \\  (note :at 0q :dur 1q :key 36 :vel 100))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    try testing.expectEqual(@as(u8, 1), out.seq.format);
    try testing.expectEqual(@as(u15, 960), out.seq.division.pulsesPerQuarter());
    try testing.expectEqual(@as(usize, 2), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 0, .set_tempo));
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 0, .time_signature));
    // The cue, and no section marker without the flag.
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 0, .marker));
    try testing.expectEqual(@as(u32, 480_000), out.seq.tracks[0].events[1].payload.tempo);
    try testing.expect(out.conductor != null);

    var with_sections = try renderSmf(
        gpa,
        &fx.doc,
        &fx.derived,
        null,
        .{ .section_markers = true },
    );
    defer with_sections.deinit();
    try testing.expectEqual(@as(usize, 2), countKind(&with_sections.seq, 0, .marker));
}

test "renderSmf: a notes lane becomes a named track of pairs, with a lane record" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kick :kind notes
        \\  (note :at 0q :dur 0.5q :key 36 :vel 110 :ch 3)
        \\  (note :at 1q :dur 0.5q :key 38 :vel 64 :ch 3))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 2), out.seq.tracks.len);
    const track = out.seq.tracks[1];
    try testing.expectEqual(Sequence.Kind.sequence_name, track.events[0].kind);
    try testing.expectEqualStrings("kick", out.seq.bytesOf(track.events[0].payload.bytes));
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 1, .note_on));
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 1, .note_off));
    try testing.expectEqual(@as(i64, 0), track.events[1].at);
    try testing.expectEqual(@as(u8, 2), track.events[1].payload.note.ch);
    try testing.expectEqual(@as(i64, 480), track.events[2].at);
    try testing.expectEqual(Sequence.Kind.note_off, track.events[2].kind);
    try testing.expectEqual(@as(u8, off_velocity), track.events[2].payload.note.vel);

    try testing.expectEqual(@as(usize, 1), out.lanes.len);
    try testing.expectEqualStrings("kick", out.lanes[0].lane);
    try testing.expectEqual(@as(u16, 2), out.lanes[0].address.smf.track);
    try testing.expect(out.lanes[0].address.smf.ch.eql(.single(2)));
}

test "renderSmf: a pair is on its own note's :ch with its own :off-vel" {
    // Plan 08: "note-on / note-off pairs on `:ch`". A lane whose notes
    // name two channels is two channels' worth of music, and it gets one
    // lane record each — together they cover every event on the track,
    // which is what a hash per `(track, ch)` pair needs.
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kit :kind notes
        \\  (note :at 0q :dur 1q :key 36 :vel 110 :ch 10 :off-vel 20)
        \\  (note :at 1q :dur 1q :key 60 :vel 90 :ch 1))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    const evs = out.seq.tracks[1].events;
    // `:ch 10` is 9 on the wire, `:ch 1` is 0.
    try testing.expectEqual(@as(u8, 9), evs[1].payload.note.ch);
    try testing.expectEqual(Sequence.Kind.note_off, evs[2].kind);
    try testing.expectEqual(@as(u8, 9), evs[2].payload.note.ch);
    try testing.expectEqual(@as(u8, 20), evs[2].payload.note.vel);
    try testing.expectEqual(@as(u8, 0), evs[3].payload.note.ch);
    // No `:off-vel` on the second note, so the note off is the 64 every
    // sequencer writes.
    try testing.expectEqual(@as(u8, 64), evs[4].payload.note.vel);

    // Two channels, two records, one track, one lane name.
    try testing.expectEqual(@as(usize, 2), out.lanes.len);
    try testing.expectEqualStrings("kit", out.lanes[0].lane);
    try testing.expectEqualStrings("kit", out.lanes[1].lane);
    try testing.expect(out.lanes[0].address.smf.ch.eql(.single(0)));
    try testing.expect(out.lanes[1].address.smf.ch.eql(.single(9)));
    try testing.expectEqual(@as(u16, 2), out.lanes[0].address.smf.track);
    try testing.expectEqual(@as(u16, 2), out.lanes[1].address.smf.track);
}

test "renderSmf: the lane record's hash is the hash of the file that comes back" {
    const gpa = testing.allocator;
    var fx = try load(gpa, test_support.native_source);
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{ .cc = 74 });
    defer out.deinit();

    var file = try smf.write(gpa, &out.seq, .{});
    defer file.deinit();
    var back = try smf.read(gpa, file.bytes);
    defer back.deinit();

    try testing.expect(out.lanes.len > 0);
    for (out.lanes) |rec| {
        const address = rec.address.smf;
        const now = records.hashSmfLane(
            &back.sequence,
            address.track - 1,
            address.ch.first(),
            back.sequence.division.pulsesPerQuarter(),
        );
        try testing.expectEqualSlices(u8, &rec.hash, &now);
    }
    const cond = records.hashSmfConductor(&back.sequence);
    try testing.expectEqualSlices(u8, &out.conductor.?.hash, &cond);
}

test "renderSmf: a linear segment is sampled at the cc rate, hold is its keyframes" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0q :value 0)
        \\  (keyframe :at 4q :value 1 :ease linear))
    );
    defer fx.deinit();

    // One sample a quarter: the two endpoints and the three between.
    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{ .cc = 74, .cc_rate = q });
    defer out.deinit();
    try testing.expectEqual(@as(usize, 5), countKind(&out.seq, 1, .control_change));
    const evs = out.seq.tracks[1].events;
    try testing.expectEqual(@as(u8, 0), evs[1].payload.control.val);
    try testing.expectEqual(@as(u8, 32), evs[2].payload.control.val);
    try testing.expectEqual(@as(u8, 64), evs[3].payload.control.val);
    try testing.expectEqual(@as(u8, 95), evs[4].payload.control.val);
    try testing.expectEqual(@as(u8, 127), evs[5].payload.control.val);
    try testing.expectEqual(@as(usize, 0), out.lanes[0].steps_only.len);

    var hold = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0q :value 0)
        \\  (keyframe :at 4q :value 1 :ease hold))
    );
    defer hold.deinit();
    var held = try renderSmf(gpa, &hold.doc, &hold.derived, null, .{ .cc = 74, .cc_rate = q });
    defer held.deinit();
    try testing.expectEqual(@as(usize, 2), countKind(&held.seq, 1, .control_change));
    try testing.expectEqual(@as(usize, 0), held.lanes[0].steps_only.len);
}

test "renderSmf: a --cc-rate past the segment never overflows the sample clock" {
    // `at = from + rate` with a rate near i64's ceiling wrapped past it;
    // the clock saturates, so the segment is its two keyframes.
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve :cc 74
        \\  (keyframe :at 1q :value 0)
        \\  (keyframe :at 2q :value 1 :ease linear))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{
        .cc_rate = std.math.maxInt(i64),
    });
    defer out.deinit();
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 1, .control_change));
}

test "renderSmf: a linear segment 2^52 ticks long is sampled within a budget, and says so" {
    // At the default rate a segment this long would be a billion events.
    // It gets `max_ramp_samples` at most, evenly, and `render_inexact`
    // names the coarser rate; the keyframes themselves are exact.
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve :cc 74
        \\  (keyframe :at 0q :value 0)
        \\  (keyframe :at 24000000bar :value 1 :ease linear))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();
    const events = countKind(&out.seq, 1, .control_change);
    try testing.expect(events <= max_ramp_samples + 2);
    try testing.expect(events > max_ramp_samples / 2);
    var said = false;
    for (out.diags.items()) |d| {
        if (d.code == .render_inexact and std.mem.indexOf(u8, d.message, "--cc-rate") != null)
            said = true;
    }
    try testing.expect(said);
}

test "renderSmf: in-cubic renders as its keyframes only, and the record says so" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve :range [0 2]
        \\  (keyframe :at 0q :value 0)
        \\  (keyframe :at 4q :value 2 :ease in-cubic))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{ .cc = 74, .cc_rate = q });
    defer out.deinit();

    // Two events, not five: tempura never evaluates a named curve.
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 1, .control_change));
    // `:range [0 2]` scales the endpoint back onto the full 7 bits.
    try testing.expectEqual(@as(u8, 127), out.seq.tracks[1].events[2].payload.control.val);
    try testing.expectEqual(@as(usize, 1), out.lanes[0].steps_only.len);
    try testing.expectEqual(@as(i64, 4 * q), out.lanes[0].steps_only[0].at);
    try testing.expectEqualStrings("in-cubic", out.lanes[0].steps_only[0].ease);
    try testing.expectEqual(Doc.SmfCurve{ .cc = 74 }, out.lanes[0].address.smf.curve.?);
}

test "renderSmf: a curve with no controller is render_cc_missing and rides in the residue" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve
        \\  (keyframe :at 0q :value 0.5))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 1), out.diags.count(.render_cc_missing));
    try testing.expectEqual(@as(usize, 1), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 0), out.lanes.len);
}

test "renderSmf: a native curve lane renders onto its own :cc, ahead of --cc, and a pair is not written" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name glow :kind curve :cc 74
        \\  (keyframe :at 0q :value 0.5))
        \\(lane :name shine :kind curve :cc 1
        \\  (keyframe :at 0q :value 0.5))
        \\(lane :name wide :kind curve :cc [1 33]
        \\  (keyframe :at 0q :value 0.5))
        \\(lane :name plain :kind curve
        \\  (keyframe :at 0q :value 0.5))
    );
    defer fx.deinit();

    // `--cc 7` reaches only the lane that names no controller of its own.
    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{ .cc = 7 });
    defer out.deinit();

    try testing.expectEqual(@as(usize, 3), out.lanes.len);
    try testing.expectEqual(Doc.SmfCurve{ .cc = 74 }, out.lanes[0].address.smf.curve.?);
    try testing.expectEqual(Doc.SmfCurve{ .cc = 1 }, out.lanes[1].address.smf.curve.?);
    try testing.expectEqual(Doc.SmfCurve{ .cc = 7 }, out.lanes[2].address.smf.curve.?);
    // The pair is the one lane left to the essence, and the diagnostic
    // says so by name.
    try testing.expectEqual(@as(usize, 1), out.diags.count(.render_cc_missing));

    // The bytes agree with the records: each lane's track carries its
    // control-change on that lane's own number and no other.
    for (out.lanes) |rec| {
        const track = out.seq.tracks[rec.address.smf.track - 1];
        var seen: usize = 0;
        for (track.events) |e| {
            if (e.kind != .control_change) continue;
            try testing.expectEqual(@as(u8, rec.address.smf.curve.?.cc), e.payload.control.num);
            seen += 1;
        }
        try testing.expectEqual(@as(usize, 1), seen);
    }
}

test "renderSmf: a query and a formula lane are residue_only" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name hats  :kind query   :query (euclid 3 8 1))
        \\(lane :name pulse :kind formula :expr (* beat 2))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    try testing.expectEqual(@as(usize, 2), out.diags.count(.residue_only));
    try testing.expectEqual(@as(usize, 1), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 0), out.lanes.len);
}

test "renderSmf: a position off the division is render_inexact and lands on the nearest pulse" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kick :kind notes
        \\  (note :at 500000t :dur 480480t :key 36 :vel 100))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{ .ppq = 96 });
    defer out.deinit();

    // 46 126 080 / 96 = 480 480 ticks to the pulse, so 500 000 is 1.04
    // pulses and its end 2.04: both land on the nearest, and the lane
    // says how many did.
    try testing.expectEqual(@as(usize, 1), out.diags.count(.render_inexact));
    try testing.expectEqual(@as(i64, 1), out.seq.tracks[1].events[1].at);
    try testing.expectEqual(@as(i64, 2), out.seq.tracks[1].events[2].at);
}

test "renderSmf: a format 0 anchor is promoted, and --format 0 keeps the one track" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kick :kind notes
        \\  (note :at 0q :dur 1q :key 36 :vel 100))
    );
    defer fx.deinit();

    var b: Sequence.Builder = .init(gpa);
    errdefer b.deinit();
    b.format = 0;
    b.division = .{ .ppq = 480 };
    const t = try b.addTrack();
    try b.addEvent(t, 0, .set_tempo, .{ .tempo = 500_000 });
    try b.addEvent(t, 0, .note_on, .{ .note = .{ .ch = 9, .key = 42, .vel = 90 } });
    try b.addEvent(t, 240, .note_off, .{ .note = .{ .ch = 9, .key = 42, .vel = 0 } });
    var base = try b.finish();
    defer base.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, &base, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 1), out.diags.count(.render_format_promoted));
    try testing.expectEqual(@as(u8, 1), out.seq.format);
    try testing.expectEqual(@as(usize, 2), out.seq.tracks.len);
    // The anchor's division rules; `--ppq` is the writer's switch.
    try testing.expectEqual(@as(u15, 480), out.seq.division.pulsesPerQuarter());
    // The anchor's own events came across untouched.
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 0, .note_on));

    var merged = try renderSmf(gpa, &fx.doc, &fx.derived, &base, .{ .format0 = true });
    defer merged.deinit();
    try testing.expectEqual(@as(usize, 0), merged.diags.count(.render_format_promoted));
    try testing.expectEqual(@as(u8, 0), merged.seq.format);
    try testing.expectEqual(@as(usize, 1), merged.seq.tracks.len);
    try testing.expectEqual(@as(u16, 1), merged.lanes[0].address.smf.track);
}

test "renderSmf: a lane past the 65 535th track is diagnosed and skipped, never narrowed" {
    // A lane record numbers its track in 16 bits, 1-based. A base with
    // 65 535 tracks leaves no number for the next one: the lane is
    // `render_channels_exhausted` and rides in the residue alone, the
    // same answer an IT lane with no channel left gets.
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 1bar)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kick :kind notes
        \\  (note :at 0q :dur 1q :key 36 :vel 100))
        \\(lane :name glow :kind curve :cc 74
        \\  (keyframe :at 0q :value 0.5 :ease hold))
    );
    defer fx.deinit();

    var b: Sequence.Builder = .init(gpa);
    errdefer b.deinit();
    b.division = .{ .ppq = 480 };
    for (0..std.math.maxInt(u16)) |_| _ = try b.addTrack();
    var base = try b.finish();
    defer base.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, &base, .{});
    defer out.deinit();
    try testing.expectEqual(@as(usize, 2), out.diags.count(.render_channels_exhausted));
    try testing.expectEqual(@as(usize, 0), out.lanes.len);
    try testing.expectEqual(@as(usize, std.math.maxInt(u16)), out.seq.tracks.len);
}

test "renderSmf: a bound lane is the anchor's own content and is not rendered again" {
    const gpa = testing.allocator;
    var fx = try test_support.smfConducted(gpa);
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, &fx.doc.midi[0].sequence, .{ .cc = 74 });
    defer out.deinit();

    // The base's two tracks, and nothing appended.
    try testing.expectEqual(@as(usize, 2), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 0), out.lanes.len);
    // A conducted document's conductor is the anchor's: no record.
    try testing.expect(out.conductor == null);
    // And the conductor track was not written a second time.
    try testing.expectEqual(@as(usize, 2), countKind(&out.seq, 0, .set_tempo));
}

test "renderSmf: a lane renders onto the base track a dump left empty for it" {
    // A dump of a file this renderer wrote keeps each consumed lane's
    // track with nothing but its name in it (`residue/reconcile.zig`,
    // "The consumption"). Rendering into such a base: the snare takes
    // its own empty track back, the base's kick track is NOT empty (a
    // DAW put a note there) and is the anchor's own, so the kick gets a
    // fresh track after it — and the numbers stay put.
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :title "ghost" :length 1bar)
        \\(tempo-point :at 0bar :qpm 120)
        \\(meter-point :at 0bar :sig [4 4])
        \\(lane :name kick :kind notes
        \\  (note :at 0bar :dur 1q :key 36))
        \\(lane :name snare :kind notes
        \\  (note :at 1q :dur 1q :key 38))
    );
    defer fx.deinit();

    var b: Sequence.Builder = .init(gpa);
    errdefer b.deinit();
    b.format = 1;
    b.division = .{ .ppq = 960 };
    const t0 = try b.addTrack();
    try b.addEvent(t0, 0, .end_of_track, .empty);
    const t1 = try b.addTrack();
    try b.addEvent(t1, 0, .sequence_name, .{ .bytes = try b.addBytes("snare") });
    try b.addEvent(t1, 1920, .end_of_track, .empty);
    const t2 = try b.addTrack();
    try b.addEvent(t2, 0, .sequence_name, .{ .bytes = try b.addBytes("kick") });
    try b.addEvent(t2, 0, .note_on, .{ .note = .{ .ch = 0, .key = 60, .vel = 100 } });
    try b.addEvent(t2, 960, .note_off, .{ .note = .{ .ch = 0, .key = 60, .vel = 64 } });
    try b.addEvent(t2, 960, .end_of_track, .empty);
    var base = try b.finish();
    defer base.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, &base, .{});
    defer out.deinit();

    // Conductor, the snare's own track, the DAW's kick track, the new
    // kick track.
    try testing.expectEqual(@as(usize, 4), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 2), out.lanes.len);
    try testing.expectEqualStrings("kick", out.lanes[0].lane);
    try testing.expectEqual(@as(u16, 4), out.lanes[0].address.smf.track);
    try testing.expectEqualStrings("snare", out.lanes[1].lane);
    try testing.expectEqual(@as(u16, 2), out.lanes[1].address.smf.track);

    // The snare's track: its name, its note pair, and the dump's
    // `end-of-track` gone (the writer places one after the last event).
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 1, .sequence_name));
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 1, .note_on));
    try testing.expectEqual(@as(usize, 0), countKind(&out.seq, 1, .end_of_track));
    // The DAW's kick track, untouched; the new one named.
    try testing.expectEqual(@as(usize, 4), out.seq.tracks[2].events.len);
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 3, .sequence_name));
    try testing.expectEqual(@as(usize, 1), countKind(&out.seq, 3, .note_on));
    // No track was new to the base's format, so nothing was promoted.
    try testing.expectEqual(@as(usize, 0), out.diags.count(.render_format_promoted));
}

test "renderSmf: every allocation failure is OutOfMemory, cleanly, with nothing leaked" {
    // Goal: prove the errdefer discipline behind "an owned struct with
    // arena-backed deinit": at EVERY allocation index the call fails with
    // error.OutOfMemory and testing.allocator sees no leak; past the last
    // index it succeeds. Bounded by the number of allocations the call
    // makes, which the loop discovers.
    const gpa = testing.allocator;
    var fx = try load(gpa, test_support.native_source);
    defer fx.deinit();

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        const result = renderSmf(failing.allocator(), &fx.doc, &fx.derived, null, .{});
        if (failing.has_induced_failure) {
            try testing.expectError(error.OutOfMemory, result);
        } else {
            var value = try result;
            value.deinit();
            break;
        }
    }
}

test "renderSmf: a placed notes lane is a track, a placed curve or events lane is residue" {
    const gpa = testing.allocator;
    var fx = try load(gpa,
        \\(timeline :length 8b :end hold)
        \\(tempo-point :at 0q :us 500000)
        \\(meter-point :at 0bar :sig [4 4])
        \\(phrase :name jump :length 4b
        \\  (lane :name hit :kind notes
        \\    (note :at 0b :dur 0.25b :key 60 :vel 100))
        \\  (lane :name return-home :kind curve
        \\    (keyframe :at 0b :value 0 :ease hold))
        \\  (lane :name launch :kind events
        \\    (event :at 0b)))
        \\(place :phrase jump :at 0b :repeat 1
        \\  (bind :lane hit :target hitNotes)
        \\  (bind :lane return-home :target recall)
        \\  (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1]))
    );
    defer fx.deinit();

    var out = try renderSmf(gpa, &fx.doc, &fx.derived, null, .{});
    defer out.deinit();

    // The placed notes are music: one track of their own, and a record
    // under the placed lane's name.
    try testing.expectEqual(@as(usize, 2), out.seq.tracks.len);
    try testing.expectEqual(@as(usize, 1), out.lanes.len);
    try testing.expectEqualStrings("jump.hit", out.lanes[0].lane);
    var notes: usize = 0;
    for (out.seq.tracks[1].events) |e| {
        if (e.kind == .note_on and e.payload.note.key == 60) notes += 1;
    }
    try testing.expectEqual(@as(usize, 1), notes);

    // A phrase lane's curve names no controller and a .mid holds no
    // events: each is a residue_only warning naming the placed lane.
    try testing.expectEqual(@as(usize, 2), out.diags.count(.residue_only));
    try testing.expect(std.mem.indexOf(
        u8,
        out.diags.items()[0].message,
        "jump.return-home",
    ) != null);
    try testing.expect(std.mem.indexOf(
        u8,
        out.diags.items()[1].message,
        "jump.launch",
    ) != null);
}
