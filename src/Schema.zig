//! The timeline vocabulary, preloaded once.
//!
//! Four portable SJON manifests make one project: `schema/tempura.sjon`
//! (the timeline tier and the only original vocabulary here),
//! `schema/midi.sjon` and `schema/it.sjon` (the sibling sets' file
//! vocabularies, hosted under `midi/` and `it/`), and `schema/pacer.sjon`
//! (a verbatim copy, so a keyframe's `:ease` is typed by pacer's own
//! `pacer/ease-spec` and any pacer form passes through a timeline
//! document). They share no head — plan 02's collision table — so one
//! aggregate resolves every bare head.
//!
//! Each is `@embedFile`'d via its build import, so the whole vocabulary
//! reaches wasm32-freestanding with no filesystem.
//!
//! This module owns the TWO-PHASE construction (pacer's `src/Schema.zig`):
//! the manifests are parsed, loaded and aggregate-validated ONCE into a
//! `sjon.Host.PreloadedSchema`, and every `validate` hands that bundle
//! back through `HostOptions.preloaded`. The document is then parsed on
//! its own, so every diagnostic span is a DOCUMENT coordinate by
//! construction — there is no manifest prefix to subtract.
//!
//! `loadCorpus` is the second bundle: `schema/tempura-corpus.sjon`, the
//! golden-corpus harness vocabulary, preloaded ALONE. It is never
//! composed with the timeline one, because a harness file is an ordered
//! script of verbs and not a document: a shared schema would put the
//! harness's own verbs into a document's scope, and every document form
//! into a `times.sjon`'s. The "never composed" test below pins exactly
//! that — five of those verbs (`plan`, `export-score`, `roundtrip`,
//! `snap`, `write`) are unreachable in the timeline bundle and all five
//! resolve in a composed one. Two bundles, never a shared schema —
//! pacer's rule for `pacer-corpus.sjon`.
//!
//! (Until 2026-09-21 the reason was a COLLISION: both manifests declared
//! a `timing` form, the `it/` tier's header section and a harness verb
//! that echoed a conductor's walk. Nothing ever implemented the verb, so
//! it is gone; the `it/` tier's `timing` still resolves.)
//!
//! Lifetime — the borrow-whole rule, pacer's outer ring: a `HostResult`
//! borrows the bundle (its plugin structs alias the preload arena), so
//! build a `Schema` once, above every result, and deinit it last.
//!
//! ```zig
//! var schema = try tempura.Schema.load(gpa);
//! defer schema.deinit();
//! var res = try tempura.Schema.validate(gpa, &schema, doc_source);
//! defer res.deinit();
//! ```

const std = @import("std");
const sjon = @import("sjon");
const Allocator = std.mem.Allocator;

const Schema = @This();

/// Explicit error set. A malformed manifest is not an error here — see
/// `load`: these manifests are `@embedFile`'d repo content, so a defect in
/// one is a build defect, not a diagnostic a caller could handle.
pub const Error = error{OutOfMemory};

/// The timeline vocabulary — plan 02's eight global heads, `place` beside
/// them, the three relation forms (`start`, `end`, `at-cue`), the
/// slot-locals under `lane` and `place`, and the `position` kind of plan
/// 03.
pub const tempura_manifest_src: [:0]const u8 = @embedFile("tempura_schema");

/// The hosted `midi/` tier: the SMF file vocabulary, core forms only.
pub const midi_manifest_src: [:0]const u8 = @embedFile("midi_schema");

/// The hosted `it/` tier: the Impulse Tracker vocabulary.
pub const it_manifest_src: [:0]const u8 = @embedFile("it_schema");

/// pacer's score manifest, copied verbatim (drift-gated by
/// `tools/pacer_schema_drift.sh`).
pub const pacer_manifest_src: [:0]const u8 = @embedFile("pacer_schema");

/// The golden-corpus harness vocabulary. Its own bundle — see the header.
pub const corpus_manifest_src: [:0]const u8 = @embedFile("corpus_schema");

/// The four timeline manifests in composition order. `plugins[i]` of a
/// bundle loaded from this follows the same order.
pub const timeline_manifest_srcs = [_][:0]const u8{
    tempura_manifest_src,
    midi_manifest_src,
    it_manifest_src,
    pacer_manifest_src,
};

/// Which `:output` members pacer's mirrored manifest advertises TODAY,
/// derived from its text at compile time — never a list hardcoded here.
///
/// A tempura document's `(bind … :output …)` is a promise to a pacer
/// runtime, and which outputs exist is a property of the manifest a
/// document is validated against, not of tempura's own vocabulary: the
/// 0.3.0 mirror declares `packet` and `age`, and a runtime built before
/// `age` refuses a pack that uses it. `manifestTriggerOutputAdvertised`
/// is the pure text question; these two constants are its answer for the
/// embedded copy, so a mirror update moves them with no second edit.
pub const pacer_trigger_outputs = struct {
    pub const packet = manifestTriggerOutputAdvertised(pacer_manifest_src, "packet");
    pub const age = manifestTriggerOutputAdvertised(pacer_manifest_src, "age");
};

/// Whether `src` — a pacer manifest's TEXT — declares a
/// `(form :name trigger …)` with a key `output` whose `:type` is a
/// value-kind whose member-set names `member`.
///
/// Pure, allocation-free and comptime-callable: the embedded mirror is
/// asked at compile time (`pacer_trigger_outputs`) and a unit test can
/// hand it a manifest that does not advertise `age`. The scan is
/// token-deep and deliberately narrow — it answers one question about
/// the repo's own drift-gated mirror, not "parse this manifest".
pub fn manifestTriggerOutputAdvertised(src: []const u8, member: []const u8) bool {
    @setEvalBranchQuota(1_000_000);
    const kind = triggerOutputType(src) orelse return false;
    return valueKindHasMember(src, kind, member);
}

/// The value-kind `(form :name trigger …)`'s `:output` key names, or null.
fn triggerOutputType(src: []const u8) ?[]const u8 {
    var t: ManifestTokens = .{ .src = src };
    var depth: usize = 0;
    var trigger_depth: usize = 0;
    var in_trigger = false;
    while (t.next()) |tok| switch (tok.kind) {
        .open => {
            depth += 1;
            if (t.afterOpenIs(&.{ "form", ":name", "trigger" })) {
                in_trigger = true;
                trigger_depth = depth;
            } else if (in_trigger and depth == trigger_depth + 1 and
                t.afterOpenIs(&.{ "key", ":name", "output" }))
            {
                if (t.symbolAfterKey(":type")) |name| return name;
            }
        },
        .close => {
            if (in_trigger and depth <= trigger_depth) in_trigger = false;
            depth -|= 1;
        },
        else => {},
    };
    return null;
}

/// Whether the value-kind named `kind` declares a `(member :name member …)`
/// anywhere in its body.
fn valueKindHasMember(src: []const u8, kind: []const u8, member: []const u8) bool {
    var t: ManifestTokens = .{ .src = src };
    var depth: usize = 0;
    var kind_depth: usize = 0;
    var in_kind = false;
    while (t.next()) |tok| switch (tok.kind) {
        .open => {
            depth += 1;
            if (!in_kind and t.afterOpenIs(&.{ "value-kind", ":name", kind })) {
                in_kind = true;
                kind_depth = depth;
            } else if (in_kind and t.afterOpenIs(&.{ "member", ":name", member })) {
                return true;
            }
        },
        .close => {
            if (in_kind and depth <= kind_depth) in_kind = false;
            depth -|= 1;
        },
        else => {},
    };
    return false;
}

/// The token scanner `manifestTriggerOutputAdvertised` needs: whitespace
/// and `;` comments skipped, `(` and `)` told apart, strings taken whole,
/// everything else a run up to the next delimiter.
const ManifestTokens = struct {
    src: []const u8,
    i: usize = 0,

    const Kind = enum { open, close, atom };
    const Token = struct { text: []const u8, kind: Kind };

    fn next(self: *ManifestTokens) ?Token {
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.i += 1;
            } else if (c == ';') {
                while (self.i < self.src.len and self.src[self.i] != '\n') self.i += 1;
            } else break;
        }
        if (self.i >= self.src.len) return null;
        const start = self.i;
        switch (self.src[self.i]) {
            '(' => {
                self.i += 1;
                return .{ .text = self.src[start..self.i], .kind = .open };
            },
            ')' => {
                self.i += 1;
                return .{ .text = self.src[start..self.i], .kind = .close };
            },
            '"' => {
                self.i += 1;
                while (self.i < self.src.len) : (self.i += 1) {
                    if (self.src[self.i] == '\\') {
                        self.i += 1;
                        continue;
                    }
                    if (self.src[self.i] == '"') {
                        self.i += 1;
                        break;
                    }
                }
                return .{ .text = self.src[start..@min(self.i, self.src.len)], .kind = .atom };
            },
            else => {
                while (self.i < self.src.len) : (self.i += 1) {
                    switch (self.src[self.i]) {
                        ' ', '\t', '\r', '\n', ';', '(', ')', '"' => break,
                        else => {},
                    }
                }
                return .{ .text = self.src[start..self.i], .kind = .atom };
            },
        }
    }

    /// The tokens right after the `(` the scanner just answered, in
    /// order, without consuming them.
    fn afterOpenIs(self: *ManifestTokens, want: []const []const u8) bool {
        const save = self.i;
        defer self.i = save;
        for (want) |w| {
            const got = self.next() orelse return false;
            if (got.kind != .atom or !std.mem.eql(u8, got.text, w)) return false;
        }
        return true;
    }

    /// The symbol after a `:key` in the form the scanner just opened,
    /// without consuming anything.
    fn symbolAfterKey(self: *ManifestTokens, key: []const u8) ?[]const u8 {
        const save = self.i;
        defer self.i = save;
        while (self.next()) |tok| {
            if (tok.kind != .atom) return null;
            if (std.mem.eql(u8, tok.text, key)) {
                const value = self.next() orelse return null;
                if (value.kind != .atom) return null;
                return value.text;
            }
        }
        return null;
    }
};

/// The loaded bundle. Borrowed by every `HostResult` built against it.
preloaded: sjon.Host.PreloadedSchema,

/// Preload the four composed timeline manifests. O(manifests), paid ONCE
/// per host.
///
/// Asserts they loaded with zero diagnostics. That is not laxity about
/// user input (the SJON discipline is collection over abort for
/// *documents*): these are repo-owned embedded manifests, so a defect in
/// one has no user to report it to. The assert is non-vacuous — the test
/// below feeds `loadSourcesUnchecked` a broken manifest and watches it diagnose.
pub fn load(gpa: Allocator) Error!Schema {
    return loadChecked(gpa, &timeline_manifest_srcs);
}

/// Preload the golden-corpus harness vocabulary ALONE. Never composed
/// with `load`'s bundle — see the module header.
pub fn loadCorpus(gpa: Allocator) Error!Schema {
    return loadChecked(gpa, &.{corpus_manifest_src});
}

/// `load` over an arbitrary set of EMBEDDED manifests — same build
/// invariant, same assert.
pub fn loadChecked(gpa: Allocator, sources: []const [:0]const u8) Error!Schema {
    var self = try loadSourcesUnchecked(gpa, sources);
    errdefer self.deinit();
    std.debug.assert(self.preloaded.diagnostics.len == 0);
    return self;
}

/// `loadChecked` without the assert: the composition a caller reaches
/// for when the manifests may legitimately disagree — the sibling-heads
/// cross-check composes vocabularies that collide with each other on
/// purpose, and the test below feeds it a broken manifest to show
/// `loadChecked`'s assert is guarding something. Production code that
/// owns its manifests calls `load` / `loadCorpus`.
pub fn loadSourcesUnchecked(gpa: Allocator, sources: []const [:0]const u8) Error!Schema {
    return .{ .preloaded = try sjon.Host.preloadSchema(gpa, sources) };
}

/// Release the bundle. Every `HostResult` built against it must be
/// deinited FIRST — see the module header.
pub fn deinit(self: *Schema) void {
    self.preloaded.deinit();
    self.* = undefined;
}

/// Validate one document against a preloaded bundle. The convenience
/// every caller wants: the document is parsed on its own and the bundle
/// rides in through `HostOptions.preloaded`, so spans are document
/// coordinates and the manifests are not re-read.
///
/// The result borrows `schema` and owns its own arena; `deinit` it before
/// the schema.
pub fn validate(
    gpa: Allocator,
    schema: *const Schema,
    source: [:0]const u8,
) sjon.Host.Error!sjon.Host.HostResult {
    return sjon.Host.validateDocument(gpa, source, .{ .preloaded = &schema.preloaded });
}

test {
    _ = @import("schema_tests.zig");
}

const t_ = std.testing;

test "Schema: the four embedded manifests preload clean and compose" {
    var schema = try load(t_.allocator);
    defer schema.deinit();

    try t_.expectEqual(@as(usize, 0), schema.preloaded.diagnostics.len);
    try t_.expect(!schema.preloaded.hasErrors());

    // Four manifests in, four plugins out, in composition order.
    try t_.expectEqual(@as(usize, 4), schema.preloaded.plugins.len);
    for ([_][]const u8{ "tempura", "midi", "it", "pacer" }, schema.preloaded.plugins) |want, got| {
        try t_.expectEqualStrings(want, got.name);
    }
}

test "Schema: load's assert is non-vacuous — a broken manifest does diagnose" {
    // Same code path as `load`, minus the assert: `:underlying` names a
    // shape that does not exist, so the loader reports and the plugin
    // carries the defect. If this came back clean, `load`'s assert would
    // be guarding nothing.
    var schema = try loadSourcesUnchecked(t_.allocator, &.{
        \\(plugin :name broken
        \\  (value-kind :name nope :underlying not-a-shape))
    });
    defer schema.deinit();

    try t_.expect(schema.preloaded.diagnostics.len > 0);
}

test "Schema: the corpus harness vocabulary preloads alone" {
    var schema = try loadCorpus(t_.allocator);
    defer schema.deinit();

    try t_.expectEqual(@as(usize, 0), schema.preloaded.diagnostics.len);
    try t_.expectEqual(@as(usize, 1), schema.preloaded.plugins.len);
    try t_.expectEqualStrings("tempura-corpus", schema.preloaded.plugins[0].name);
}

test "Schema: the corpus and timeline vocabularies are never composed" {
    // One project, one vocabulary: a harness file is an ordered script of
    // verbs and not a document, so nothing it declares belongs in a
    // `(timeline …)`'s scope — and composing the two bundles would put
    // every one of its verbs there.
    //
    // Until 2026-09-21 the proof was a COLLISION: both manifests
    // declared a `timing` form — the `it/` tier's header section, and the
    // harness verb that echoed a conductor's walk — so a composed
    // aggregate reported `timing` ambiguous. That verb is gone (nothing
    // ever implemented it; `corpus_runner.zig`'s header has the reason),
    // and with it the collision, so the claim is made the other way
    // round: a harness verb is out of a document's reach, and WOULD be in
    // it if the two bundles were one.
    const verbs = [_][]const u8{ "plan", "export-score", "roundtrip", "snap", "write" };

    var one = try load(t_.allocator);
    defer one.deinit();
    for (verbs) |verb| {
        try t_.expect(one.preloaded.schema.lookupForm(verb, null) != .found);
    }
    // …and the `it/` tier's own `timing` still resolves in the document
    // bundle, which is the half of the old collision that was never the
    // harness's to give up.
    try t_.expect(one.preloaded.schema.lookupForm("timing", null) == .found);

    var both = try loadSourcesUnchecked(
        t_.allocator,
        &(timeline_manifest_srcs ++ [_][:0]const u8{corpus_manifest_src}),
    );
    defer both.deinit();
    for (verbs) |verb| {
        try t_.expect(both.preloaded.schema.lookupForm(verb, null) == .found);
    }
}

test "Schema: the timeline vocabulary is reachable through the bundle" {
    var schema = try load(t_.allocator);
    defer schema.deinit();

    // Plan 02's eight global heads, `place`, and the three relation forms
    // beside them: `(start …)`, `(end …)` and `(at-cue …)` are VALUES a
    // position slot holds, but a keyed value resolves its body against
    // GLOBAL forms only, so they have to be global to be reachable at all.
    for ([_][]const u8{
        "timeline", "anchor",     "tempo-point", "meter-point",
        "section",  "cue",        "lane",        "phrase",
        "place",    "start",      "end",         "at-cue",
    }) |head| {
        try t_.expect(schema.preloaded.schema.lookupForm(head, null) == .found);
    }
    // …and `note` / `keyframe` / `clip` / `event` / `bind` are NOT among
    // them: they are slot-local to `(lane …)` and `(place …)`, so the
    // only way to reach one is through its parent's positional head-set.
    for ([_][]const u8{ "note", "keyframe", "clip", "event", "bind" }) |head| {
        try t_.expect(schema.preloaded.schema.lookupForm(head, null) != .found);
    }
}

test "Schema: pacer's mirrored manifest advertises the trigger outputs both ways" {
    // The one hardcoded-looking claim this slice is allowed: the 0.3.0
    // mirror declares `packet` (the default, every trigger wrote it
    // before `:output` existed) and `age` (the scalar projection). A
    // mirror update that drops one moves the constant the checks take.
    try t_.expect(pacer_trigger_outputs.packet);
    try t_.expect(pacer_trigger_outputs.age);

    // The predicate is a question about a TEXT, not about our copy: a
    // manifest that never mentions `age` answers false, and one with no
    // trigger form at all answers false for both.
    const without_age =
        \\(plugin :name p
        \\  (value-kind :name trigger-output
        \\    :underlying symbol
        \\    :members (member-set
        \\      (member :name packet :description "the packet")))
        \\  (form :name trigger
        \\    (key :name output :type trigger-output :optional true)))
    ;
    try t_.expect(manifestTriggerOutputAdvertised(without_age, "packet"));
    try t_.expect(!manifestTriggerOutputAdvertised(without_age, "age"));
    try t_.expect(!manifestTriggerOutputAdvertised("(plugin :name bare)", "packet"));

    // …and a key `output` on SOME OTHER form, typed by a kind that has
    // the member, says nothing about the trigger.
    const other_kind =
        \\(plugin :name p
        \\  (value-kind :name elsewhere
        \\    :underlying symbol
        \\    :members (member-set (member :name age :description "x")))
        \\  (form :name trigger
        \\    (key :name at :type elsewhere :optional true)))
    ;
    try t_.expect(!manifestTriggerOutputAdvertised(other_kind, "age"));
}

test "Schema: no manifest declares a :version — one spelling of the version, not two" {
    // `:version` exists to be pinned by a `(use-plugin … :version …)` a
    // timeline document never writes (the schema is preloaded, not
    // resolved by name), so a number here is read by nobody and drifts
    // from the real one in `build.zig.zon` / `src/root.zig`. pacer's copy
    // declares none for the same reason, and the drift check keeps it so.
    var schema = try load(t_.allocator);
    defer schema.deinit();

    for (schema.preloaded.plugins) |p| try t_.expectEqualStrings("", p.version);
}

test "Schema: the workspace project file composes these same four manifests" {
    // `sjon-project.sjon` is what `sjon-lsp` and the `sjon` CLI read to
    // learn the timeline vocabulary; the five `manifest_src` constants
    // are what every host embeds. Nothing but this test says they are the
    // same files — a renamed manifest, a stale `:plugins` path or a
    // typo'd project key costs every example and every corpus document
    // its editor support and breaks nothing that builds.
    //
    // The route is the real one: `sjon.loadProject` over the repo root is
    // precisely what an LSP handler calls.
    const repo_root = @import("build_options").repo_root;

    var project = try sjon.loadProject(t_.allocator, .{
        .project_root = repo_root,
        .io = t_.io,
    });
    defer project.deinit();

    // Project-file parse failures, unknown project keys (advisory) and
    // per-manifest load failures all land here.
    try t_.expectEqual(@as(usize, 0), project.diagnostics.len);

    // `plugins[0]` is `core`, seeded by the loader; the four are what the
    // project file contributed — and the harness manifest is NOT among
    // them (see the module header). Membership, not order: the resolver
    // decides the order it loads a project's `:plugins` in, and nothing
    // downstream depends on it (the four share no head).
    try t_.expectEqual(@as(usize, 5), project.plugins.len);
    for ([_][]const u8{ "tempura", "midi", "it", "pacer" }) |want| {
        var found = false;
        for (project.plugins[1..]) |got| {
            if (std.mem.eql(u8, want, got.name)) found = true;
        }
        if (!found) {
            std.debug.print("sjon-project.sjon does not compose `{s}`\n", .{want});
            return error.ProjectPluginMissing;
        }
    }
    for (project.plugins[1..]) |got| {
        try t_.expect(!std.mem.eql(u8, "tempura-corpus", got.name));
        try t_.expect(!std.mem.eql(u8, "tempura-catalog", got.name));
    }

    // Head for head: every form a host preloads resolves through the
    // workspace schema an editor builds, with no `ambiguous_form`.
    var schema = try load(t_.allocator);
    defer schema.deinit();
    for (schema.preloaded.plugins) |plugin| {
        for (plugin.forms) |form| {
            try t_.expect(project.schema.lookupForm(form.name, plugin.name) == .found);
        }
    }
}
