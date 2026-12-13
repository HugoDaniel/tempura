//! `src/edit/` — the edit engine (P105, plan 07).
//!
//! An operation is a PURE FUNCTION from a document and an ask to a list
//! of SJON edit actions, never a mutation of an in-memory model:
//!
//! ```zig
//! var loaded = try doc.fromSource(gpa, &schema, source, null);
//! defer loaded.deinit();
//! var tree = try sjon.parse(gpa, source);
//! defer tree.deinit();
//!
//! var p = try edit.plan(gpa, &loaded.doc, &tree, .{ .retime = .{
//!     .sel = .{ .lanes = &.{"flash"}, .kinds = .notes },
//!     .delta = time.Grid.TPQ,
//! } });
//! defer p.deinit();
//!
//! var applied = try edit.apply(gpa, source, &p);
//! defer applied.deinit();
//! ```
//!
//! The host applies the actions with SJON's structural editor
//! (`SJON/docs/LANGUAGE.md` §11), re-parses, and the document is what it
//! says. There is no undo STACK here — one revision-checked step back per
//! transaction (`transaction.zig`), and the host still owns anything
//! longer — no dirty flag and no object identity: an address is a path
//! plus a root, and it is re-derived after every apply — SJON's own rule
//! (§11.2, "A path plus a root is an address, and an address is where a
//! node is, not which node it is").
//!
//! The files:
//!
//!   * `Op.zig` — what an editor can ask for, and `fromJson`.
//!   * `Select.zig` — which lanes, ticks, kinds and keys an ask is about.
//!   * `Plan.zig` — the actions, as text, with the diagnostics and the
//!     summary; a refusal is an empty action list and a diagnostic with
//!     the span of the form it refused on.
//!   * `apply.zig` — the actions sequenced so every address is valid when
//!     it is reached, spliced with layout `.preserve`.
//!   * `host.zig` — what every host does with an operation's JSON
//!     (`planJson`), and the load errors the CLI will not edit over.
//!   * `revision.zig` — a document's revision, and `plan_stale`'s sentence.
//!   * `transaction.zig` — several operations as ONE all-or-nothing
//!     transaction, and the one level of undo a host keeps for it.
//!   * `scan.zig` — where the bytes of a JSON value are, without a tree.
//!   * `ops_native.zig` — every row of plan 07's table that acts on
//!     content the document holds itself.
//!   * `ops_bound.zig` — the front door, and the rows that act on
//!     content an anchor's inline dump holds: the `(note-on, note-off)`
//!     pairs and controller events of a `(midi/mtrk …)`, the `(ev …)`
//!     cells of an `(it/pattern …)`, and `materialize`.
//!   * `Snap.zig` / `ops_quantize.zig` — where the grid lines are, and
//!     the two operations that move a selection onto them.
//!   * `locate.zig` / `value.zig` — the two joins: a `Doc` node's span to
//!     a SJON address, and a value to the JSON an action carries.
//!
//! ## Positions written against a landmark
//!
//! A position written against a landmark — `(start close -1b)`,
//! `(end chorus)`, `(at-cue accent)` — moves by its OFFSET. A `retime`, a
//! `quantize` or a `nudge` on a form whose `:at` is a relation writes the
//! relation with the offset that lands where the operation asked, and
//! never a literal: an offset that was written keeps its unit, and one
//! that was omitted is gained only when the move needs it — in beats while
//! that is at most three decimal digits, otherwise in ticks. A landmark's
//! own move is a `retime` or a `resize` on the section or the cue, and
//! every form written against it follows with no text of its own changed.
//! An offset that cannot land where the edit puts it is refused before
//! anything is written, with the loader's code for the fact
//! (`position_negative`, `tick_overflow`, `offset_unsupported`,
//! `position_not_integer`).
//!
//! A section keeps the closing it was written with. A `retime` moves its
//! start and writes only `:at`: `:dur` follows the start, a literal
//! `:until` stays where it was written, and a relational `:until` stays
//! glued to its landmark. A `resize` moves the end — `:dur` stays `:dur`,
//! a literal `:until` is re-spelled as a position, a relational `:until`
//! takes the offset — and never writes a `:dur` beside a `:until`. A plan
//! that would close a section before it opens is `bounds_reversed`, said
//! at the `:until` token.
//!
//! A `(place …)` is a selectable root, `"kinds": ["place"]`: it moves by
//! its `:at` as above, `resize` sets its `:repeat` (it has no `:dur`), and
//! `remove` takes it out. An operation about a kind a placement is not is
//! `edit_range_empty` over placements alone, and skips them in a mixed
//! selection.
//!
//! A `duplicate` of a form written against a landmark keeps the relation:
//! the copy is positioned by the SAME landmark, its offset carrying the
//! copy's displacement, so the landmark's next move carries the copy too.
//! A copy whose offset could not land is refused as a move's would be.
//!
//! A plan that moves a landmark asks every relation left as written — a
//! formula lane's `(since …)` / `(progress …)` origins included — whether
//! it still lands where the landmark is going.
//!
//! ## Names, and the landmarks that are removed
//!
//! `rename` follows every reference to the name it changes: a section's
//! `:name` and a cue's `:id` on the declaration AND on the landmark token
//! of every relation naming it (a `replace` where the author wrote the
//! token, inside a formula lane's `:expr` too); a lane's `:name` on every
//! lane so called and on the `(bind :lane …)` of every placement; a
//! phrase's on the clips and the `(place :phrase …)`; a target's on the
//! lanes and the `(bind :target …)`; an anchor's as before. A name another
//! form already holds is refused with `edit_name_taken` where the loader
//! makes that name unique; renaming to the name a form already has is the
//! no-op it always was.
//!
//! `remove` of a section or a cue that relations the plan LEAVES would
//! still name is refused with `edit_reference_in_use` — how many, and the
//! first of them in document order — rather than leaving a document that
//! cannot reload. A reference whose own form goes in the same plan does
//! not count.
//!
//! ## `reorder` — a declaration moved
//!
//! `{"op":"reorder","what":"section","name":"close","after":"chorus"}` moves
//! a `(section …)` declaration to stand directly after another section's
//! root; `"before"` moves it directly before. Exactly one of the two. The
//! plan is one move — `remove_root` where the root stands, `insert_root` of
//! the root's own value where the removal leaves room — and nothing
//! resolves differently afterwards, forward references being legal. Already
//! in that place is `edit_range_empty`; a name no section holds is said as a
//! rename says it. The root travels as its VALUE, which carries no comments,
//! and the run that led it goes with the removal: a comment inside it or on
//! the lines that lead it is lost, and said (`edit_trivia_lost`, a warning).
//!
//! ## `retarget` — a relation re-pointed at another landmark
//!
//! `{"op":"retarget","sel":{"lanes":["zoom"]},"to":"wide"}` re-points the
//! relations a selection reaches at the landmark `"to"` names, keeping
//! every offset as written. Four rules:
//!
//!   * **What it reaches.** Every resolved target's `:at` relation, a
//!     section's `:until` relation, and — for a formula lane, which has no
//!     content targets — the origins of every lane `sel.lanes` NAMES (a
//!     `range` keeps those that resolve inside it; a `kinds` filter does
//!     not reach them). `"to"` is a section's `:name` for `(start …)` and
//!     `(end …)`, a cue's `:id` for `(at-cue …)`; an optional `"edge"`
//!     (`"start"`, `"end"`, `"at-cue"`) narrows it to relations of that
//!     edge. Targets positioned literally are left alone and counted in an
//!     info note; when nothing was retargeted it is `edit_range_empty`.
//!   * **The landmark has to exist.** `edit_reference_dangling` otherwise,
//!     at the landmark token of the first relation it would rewrite.
//!   * **The landmarks may not end up on a circle.** A rewrite that
//!     positions a landmark makes wait on itself is the loader's
//!     `reference_cycle`, with the loader's path in its message.
//!   * **The document has to still resolve.** Asked of the document as the
//!     retarget leaves it, the way a move's landmark table is asked: a
//!     relation that would not land (`position_negative`, `tick_overflow`,
//!     `offset_unsupported`, the loader's code at the loader's token) and a
//!     section that would close before it opens (`bounds_reversed`). One
//!     refusal — the first fact that stops the retarget.
//!
//! The write is the smallest there is: the landmark TOKEN is replaced
//! where the author wrote it — a keyframe's `:at`, a section's `:until`, a
//! formula lane's `:expr` — so the relation keeps its layout, the
//! expression around an origin keeps every byte, and a comment inside the
//! expression survives.
//!
//! ## The transaction, the revision and the record
//!
//! Several operations are ONE transaction (`transaction.run`): each is
//! planned over the document the one before it produced, REOPENED from its
//! own serialized text through the host's loader, and the document is
//! committed only if every step's opens. A step that cannot go through
//! stops the whole transaction with its own diagnostics, and the caller's
//! text is never written.
//!
//! ```json
//! [{"op":"rename","what":"section","from":"close","to":"intake"},
//!  {"op":"reorder","what":"section","name":"intake","after":"chorus"}]
//! ```
//!
//! is the Tide proposal's third row as one `tempura edit DOC --ops`, where
//! the second operation names a section the first one made.
//!
//! A document's REVISION is the SHA-256 of its source bytes
//! (`revision.zig`), 64 lowercase hex characters any host can compute
//! without tempura. A plan carries the revision of the text it was made
//! against and `apply` commits it against no other (`plan_stale`); a
//! transaction may be asked of the document at one revision the caller
//! was told (`Options.expect`). What a committed transaction remembers is
//! a `History` — the text it started from and the two revisions — and
//! `transaction.undo` gives that text back only while the document is
//! still the one the transaction left. `tempura edit --record PATH` writes
//! that history as JSON for a later `--undo PATH`.
//!
//! ## `Op.fromJson` — the CLI's `--op '<json>'` spelling
//!
//! One JSON object, `"op"` naming the operation and the rest its
//! payload. **Every position is a TICK** (plan 03's grid, `TPQ =
//! 46 126 080` per quarter note): the spelling a tick reaches the
//! document in is the printer's rule, not the caller's choice.
//!
//! A `"sel"` is `{"lanes": [name…], "range": [from, to), "kinds":
//! [note|keyframe|clip|section|cue|place…], "keys": [0..127…]}`, and every
//! field of it is optional — an omitted one is "every". A selection that
//! names lanes is about lane CONTENT, so it never reaches the sections,
//! cues and placements, which are roots.
//!
//! ```json
//! {"op":"insert","lane":"flash","note":{"at":0,"dur":23063040,"key":36,"vel":110}}
//! {"op":"insert","section":{"name":"outro","at":737617280,"dur":737617280}}
//! {"op":"remove","sel":{"lanes":["flash"],"range":[0,184504320]}}
//! {"op":"retime","sel":{"kinds":["note"]},"delta":46126080}
//! {"op":"retime","sel":{"kinds":["cue"]},"to":184504320}
//! {"op":"revalue","sel":{"kinds":["keyframe"]},"value":[0.1,0.2,0.3]}
//! {"op":"ease","sel":{"kinds":["keyframe"]},"ease":"(spring :damping 0.5)"}
//! {"op":"resize","sel":{"kinds":["note"]},"dur":46126080}
//! {"op":"resize","sel":{"kinds":["clip"]},"repeat":3}
//! {"op":"resize","sel":{"kinds":["place"]},"repeat":2}
//! {"op":"velocity","sel":{"keys":[36]},"vel":64}
//! {"op":"split","sel":{"kinds":["clip"]},"at":276756480}
//! {"op":"merge","sel":{"kinds":["clip"]}}
//! {"op":"duplicate","sel":{"lanes":["flash"]},"delta":184504320}
//! {"op":"quantize","sel":{},"grid":"1/8","strength":0.5,"swing":0.25,"dur-too":false}
//! {"op":"nudge","sel":{},"grid":"1/16","count":1}
//! {"op":"nudge","sel":{},"ticks":-120}
//! {"op":"transpose","sel":{"kinds":["note"]},"semitones":12}
//! {"op":"stretch","from":0,"to":184504320,"p":3,"q":2}
//! {"op":"insert-tempo","at":184504320,"qpm":140,"mode":"wall-clock"}
//! {"op":"insert-tempo","at":0,"us":500000}
//! {"op":"insert-meter","at":184504320,"sig":[3,4]}
//! {"op":"rename","what":"phrase","from":"fill","to":"roll"}
//! {"op":"rename","what":"cue","from":"accent","to":"downbeat"}
//! {"op":"reorder","what":"section","name":"close","after":"chorus"}
//! {"op":"reorder","what":"section","name":"wide","before":"close"}
//! {"op":"retarget","sel":{"lanes":["zoom"]},"to":"wide"}
//! {"op":"retarget","sel":{"lanes":["zoom"]},"to":"wide","edge":"end"}
//! {"op":"retarget","sel":{"kinds":["section"],"range":[0,46126080]},"to":"chorus"}
//! {"op":"bind","lane":"pad","anchor":"song","track":1,"ch":2,"key":36}
//! {"op":"bind","lane":"bass","anchor":"song","channel":5,"column":"vol"}
//! {"op":"unbind","lane":"kick"}
//! {"op":"materialize","lane":"kick"}
//! {"op":"retime","sel":{"lanes":["lead"]},"delta":46126080,"allow-shared":true}
//! ```
//!
//! `"allow-shared"` rides on `retime`, `remove` and `velocity`, and says
//! the ask means EVERY occurrence of a bound Impulse Tracker cell whose
//! pattern more than one order plays. Without it such an edit is
//! `edit_pattern_shared` — a pattern is stored once and played many
//! times, so a volume, a removal and a move inside it all change every
//! place it sounds (plan 07, "Bound content, precisely").
//!
//! `"grid"` is `1/4`, `1/8`, `1/12`, `1/16`, `1/32`, `1bar` or `1b`.
//! `"what"` on a rename is `lane`, `section`, `cue`, `phrase`, `target` or
//! `anchor` — a cue by its `:id`, the landmark an `(at-cue …)` lands on, and
//! never by its display `:name`. A `reorder` carries exactly one of
//! `"after"` and `"before"`, each naming another section. An `insert` carries
//! exactly one of `note`, `keyframe`,
//! `clip`, `section`, `cue`, `lane`, `phrase`; the first three go into
//! the `"lane"` named beside them and the rest are roots. Channels are
//! written as a musician counts them (`"ch":1` is the first), the way the
//! document spells them.
//!
//! Anything that is not an operation comes back as a diagnostic on the
//! returned value, never as an error: `--op` is user input like any
//! other.

const op_file = @import("Op.zig");
const plan_file = @import("Plan.zig");
const apply_file = @import("apply.zig");
const select_file = @import("Select.zig");
const snap_file = @import("Snap.zig");
const locate = @import("locate.zig");
const value = @import("value.zig");
const host = @import("host.zig");

// ---- the ask ----

/// Every operation of plan 07's table that acts on native content.
pub const Op = op_file.Op;
/// Read one operation from the CLI's `--op '<json>'` spelling. See the
/// header.
pub const fromJson = op_file.fromJson;
/// What `fromJson` answers: the operation, or the reasons it is not one.
pub const Parsed = op_file.Parsed;
/// By ticks, or by counted steps of a grid.
pub const Delta = op_file.Delta;

/// Which lanes, which ticks, which kinds, which keys.
pub const Select = select_file.Select;
pub const Kind = select_file.Kind;
pub const Kinds = select_file.Kinds;
pub const Target = select_file.Target;
/// Resolve a selection against a document.
pub const resolve = select_file.resolve;

// ---- the answer ----

/// The plan: SJON edit actions as text, the diagnostics, and the counts.
pub const Plan = plan_file.Plan;
/// One SJON edit action (§11.1).
pub const Action = plan_file.Action;
/// Which of SJON's eight structural operations an action is.
pub const ActionKind = plan_file.Kind;
/// What a plan does, in counts.
pub const Summary = plan_file.Summary;

/// Every native operation's planner.
pub const ops_native = @import("ops_native.zig");
/// Every bound operation's planner.
pub const ops_bound = @import("ops_bound.zig");
/// Plan an operation over a document. Pure, total, deterministic.
pub const plan = ops_bound.plan;
/// `plan` for a caller that already holds the document's map — the one
/// `doc.fromSource` returned. The map is the DOCUMENT LAYER's
/// (`doc.fromSjon.mapOf`), and handing it in saves deriving it twice.
pub const planWith = ops_bound.planWith;
/// Read an action list back into a `Plan` — `Plan.text()`'s inverse, and
/// what a host hands `tpr_apply` when it has looked at a plan and struck
/// a line out (plan 10's row: "actions as JSON → the document
/// re-loaded"). Total: an array that is not one is a refusal with a
/// diagnostic, never an error.
pub const fromActionsJson = plan_file.fromActionsJson;
/// `fromActionsJson` for either way a host hands a plan back: the array,
/// or the object `{"revision": "<64 hex>", "actions": […]}` that states
/// the revision the list was made at — which `apply` then holds it to.
pub const fromHandedJson = plan_file.fromHandedJson;
/// Where the bytes of a JSON value are, without a tree: how a host's own
/// code tells a transaction's payload and a handed-back list apart.
pub const scan = @import("scan.zig");
/// Plan an operation's `--op` JSON over a loaded document — the three
/// calls every host that edits makes (`host.zig`): the plan, or why the
/// ask was not an operation.
pub const planJson = host.planJson;
/// What `planJson` answers.
pub const Planned = host.Planned;
/// Which load errors an edit cannot be planned over — the CLI's gate,
/// which the wasm does not apply (`host.zig`'s header says why).
pub const blocksEdit = host.blocksEdit;
/// `blocksEdit` over a whole report: whether any ERROR in it blocks.
pub const anyBlocksEdit = host.anyBlocksEdit;
/// Apply a plan to a document's bytes, layout preserved.
pub const apply = apply_file.apply;
/// What `apply` returns.
pub const Applied = apply_file.Applied;
/// Inline an anchor: its file's tier as `insert_root` actions straight
/// after its `(anchor …)` — what `tempura inline` plans, callable by any
/// host holding the bytes (`inline_anchor.zig`, the one file here that
/// reads a file's bytes, and says why).
pub const inline_anchor = @import("inline_anchor.zig");
/// `inline_anchor.inlineAnchor`: the anchor's bytes in, an `Inlined` out.
pub const inlineAnchor = inline_anchor.inlineAnchor;

// ---- the transaction ----

/// A document's revision — the SHA-256 of its source bytes, as 64
/// lowercase hex characters (`revision(source)`) — and the one
/// `plan_stale` sentence every host says when a revision does not match.
pub const revision = @import("revision.zig");
/// Several operations as ONE transaction: `run` plans each over the
/// document the one before it produced and reopened, and commits only if
/// every step's document opens; `History` and `undo` are the one
/// revision-checked step back.
pub const transaction = @import("transaction.zig");
/// `transaction.run(gpa, source, ops, options)`: a `done` document to
/// install, or a `refused` transaction with the step that stopped it.
pub const run = transaction.run;
/// `transaction.undo(gpa, history, current)`: the transaction's `before`
/// text while `current` is at its `after`, else null.
pub const undo = transaction.undo;
/// What one committed transaction remembers.
pub const History = transaction.History;

// ---- the grid ----

/// Where the grid lines are, under the meter map.
pub const Snap = snap_file;
/// A subdivision, a bar or a beat.
pub const Grid = snap_file.Grid;
/// Quantize's and nudge's own arithmetic.
pub const ops_quantize = @import("ops_quantize.zig");

/// A node's address: the root its path starts at, and the steps down.
pub const Site = locate.Site;

/// This part's error set: only resource exhaustion. Every defect of a
/// document or of an operation is a diagnostic on a returned value.
pub const Error = error{OutOfMemory};

test {
    _ = op_file;
    _ = plan_file;
    _ = apply_file;
    _ = select_file;
    _ = snap_file;
    _ = locate;
    _ = value;
    _ = ops_native;
    _ = ops_bound;
    _ = ops_quantize;
    _ = inline_anchor;
    _ = host;
    _ = revision;
    _ = scan;
    _ = transaction;
}
