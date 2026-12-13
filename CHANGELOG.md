# Changelog

## 0.2.0 — 2026-12-13

### Timeline language

- **A position may name a landmark.** `(start close)`, `(end close -1b)` and
  `(at-cue accent 0.25b)` stand wherever a position does — a section's `:at`
  and `:until`, a cue's `:at`, a note's, a keyframe's, a clip's, an event's, a
  placement's — and are resolved once per document, in dependency order, with
  forward references: a section may open where another closes. An offset is
  signed and carries a unit like every position. This build resolves `q`, `t`
  and `b` offsets across any tempo change inside one meter, and rounds once;
  a `bar`, `s` or `f` offset, or a beat offset whose landing crosses a meter
  change, is `offset_unsupported` (a new code). Inside a phrase every
  position stays a literal.
- **A section closes by a length or where a landmark is.** `:dur` and
  `:until` are exactly one: `:until 52b`, or `:until (start chorus)`, whose
  edge is the other section's start. Sections may overlap, leave gaps or be
  empty; an end that lands before the start is `bounds_reversed` (new).
- **A cue has an `:id`.** It is what an `(at-cue …)` relation lands on and is
  unique per document when written. The `:name` is prose a host displays and
  may repeat.
- **A relation that does not resolve has its own answer.** Six new codes:
  `relation_invalid` (a malformed relation, or one where no relation may be
  written), `reference_cycle` (landmarks that wait on one another, every
  message naming the path), `reference_unresolved` (a landmark that exists
  but never settled), `reference_dangling` (inside a formula lane's `:expr`,
  which SJON does not resolve — outside one, a name no form declares stays
  SJON's `not_cross_ref`), and `bounds_reversed` and `offset_unsupported`.
  Each is said at the relation's own span, or at the token that is wrong.
- **A formula lane's expression may name a landmark.** `(since (start chorus))`
  is signed musical beats since the cut, negative before it, and
  `(progress (start close) (end close) :outside clamp)` is 0 at the first and
  1 at the second, clamped or unbounded with `:outside extend`. Either may
  sit anywhere in a compound expression — `(+ 17 (since (start close)))` —
  and each lowers to a pacer expression over `beat`. A window that does not
  open before it closes is `origin_span`; a score with no exact lowering —
  positions on pacer's seconds fallback, or a meter whose beat changes length
  — refuses the lane with `origin_unsupported` rather than emit a score that
  carries an unlowered origin; a `(since …)` or `(progress …)` that is not
  one is `origin_invalid`. All three are new.
- **Events, and one placement for a whole phrase.** `(lane :kind events
  (event :at 0b))` holds points — no pitch, velocity or duration — lives
  inside a phrase, and writes through the target a `(place …)` binds it to.
  `(place :phrase jump :at (start chorus -1b) :repeat 3 (bind :lane launch
  :target jumpPacket …))` convenes several lanes on several targets and plays
  the phrase once per repetition; a legacy `(clip …)` still places one lane.
  Twelve new codes say what is wrong with one: `lane_children_mixed`,
  `events_lane_unplaced`, `bind_lane_missing`, `bind_lane_count` (every lane
  of a placed phrase is bound, and to any one target only once),
  `bind_lane_kind`, `bind_output_invalid`, `bind_arity_mismatch`,
  `event_output_unsupported`, `place_writer_conflict`, `expansion_limit`,
  and two warnings, `event_schedule_empty` and `event_collision`.
- **A repeat count is bounded before anything is placed.** `:repeat` has no
  maximum, and the tick grid's ceiling is too far away to be the bound:
  `:repeat 4000000000` of an eight-beat phrase in a sixteen-beat piece let
  twenty-four million repeats land, which is three gigabytes to derive and
  an out of memory in the wasm. A clip or a placement that would place more
  than 1,048,576 items on one lane now places nothing there and says
  `expansion_limit` before a byte is allocated for the lane, naming the
  placer and the count; every other lane still places. Nothing a document
  could spell literally is near the line, and a legacy clip shares the rule
  with a placement.

### Export

- **A placement exports as writers at the score's root.** An events lane's
  bind exports a global idle track — what the target holds before the first
  onset — followed by a `(trigger …)` whose `:at` is every onset of every
  repetition; a bound curve lane exports one `(track …)` per binding with
  its easing kept. Onsets that quantize onto one pacer tick are merged, said
  once with `event_collision`, and every source stays in the position map.
  At the final onset the packet's phase holds at 1 while its fourth
  component keeps counting.
- **A scalar trigger age.** `(bind :lane launch :target jumpAge :output age
  :idle -1)` exports a scalar idle track followed by the same trigger with
  `:output age`, pacer 0.3.0's native spelling, under a header that says the
  score needs pacer 0.3.0 or newer. The age is bit for bit the packet's
  fourth component, before, at and after every onset and however the driver
  is seeked. A packet-only export is byte for byte what it was and spells no
  `:output`, so a 0.2.0 runtime still loads it. Which outputs exist is read
  from the mirrored pacer manifest, never a list of this build's: `:output
  age` against a manifest without it is `event_output_unsupported`, and an
  idle that is not the target's arity is `bind_arity_mismatch`.
- **A music file says what it leaves out.** A placed events lane and a placed
  curve lane ride in a `.mid`'s or `.it`'s residue alone, and the build says
  so for each (`residue_only`): point events and phrase automation are not
  a file's to render.
- **The position map reaches a placed write.** Each trigger `:at` element
  has its entry, naming the phrase child it came from and the `(place …)`
  that placed it; entries for everything else are where they were.

### Surfaces

- **The timeline blob names what resolved.** `'TPTL'` gains four sections,
  appended and skipped by length by a decoder that predates them:
  `'TCID'` (cue ids), `'TEND'` (how each section closes), `'TREL'` (one
  64-byte record per relation that resolved: where it landed, its owner, its
  edge, the landmark it names, the offset, and the spans of the relation
  form, the landmark's token and the offset token — a section's or cue's, a
  note's, keyframe's, clip's, placement's or origin's, with appended owners
  6 `placement`, 7 `origin from` and 8 `origin until`) and `'TPLC'` (the
  placement lanes: placement, binding, target and output). A document with
  none of them encodes to exactly the bytes it always did.
  `TIMELINE_VERSION` stays 1.
- **The position map gets a versioned companion.** `'TPOR'` (version 1)
  says, for every mapped position that has something to say, what each
  contributing span is — a role, and on the four relation roles the edge it
  lands on — and for a placed write the `(place …)`, `(bind …)`, phrase
  child and repeat that put it there; plus every formula lane origin the
  export lowered, with the tick each end landed on and the form that
  declares its landmark. `tempura export-score --origins` writes it as JSON
  beside the score by `--map`'s rule (`<score>.origins`, or stderr), its
  writes' `entry` indices addressing that same invocation's map;
  `Tempura#exportScoreOrigins()` and `decodeOrigins()` answer it in the
  package. `'TPMP'`'s bytes, `.map` JSON and every existing map golden are
  unchanged.
- **The CLI's timeline JSON completes the same table.** A placement lane
  carries its `output` (`packet` or `age`) and the placement's
  `at_relation`; a formula lane's `relations` array carries each origin end
  with `part` (`from` or `until`) and its resolved tick. The package answers
  `output: null` on every other lane; the CLI's JSON omits the key there, so
  its golden for a document without a placement is byte for byte what it was.
- **The package and the CLI say the same.** `Tempura#timeline()` answers
  each section's `endKind`, each cue's `id`, one `relations` list, and on a
  placement lane its `placement`, `binding`, `target` and `output`;
  `tempura timeline --json` answers the same facts in its own spelling.
  `ops.js` gains `retarget` and `reorder`, and `resize`'s `repeat` reaches a
  placement.
- **`Diag.Code` gains twenty-six codes, appended (92 to 117).** Every
  ordinal before them is where it was.

### Compatibility

- **Pacer 0.3.0.** `schema/pacer.sjon` is re-copied verbatim from the public
  release commit `782bbfe`. Against 0.2.0 the manifest gains one key: a
  `(trigger …)` may name `:output packet`, the default and what every trigger
  wrote before, or `:output age`. Nothing tempura exports changes with this
  alone; existing packet exports are byte for byte what they were.
- `npm/tempura/pacer-pin.json` names `@mr_hugo/pacer` 0.3.0, whose `pacer.wasm`
  is `5f6449aa…`. Pacer stays a development-only dependency. The landing proof
  (`npm/tempura/test/landing.test.js`) now refuses a driver whose SHA-256 is not
  the pinned one, so the gate says which driver proved the positions.
- The provenance in `tools/pacer_schema_drift.sh`, `CLAUDE.md` and
  `THIRD_PARTY_NOTICES.md` follows the copy (copied 2026-12-13).
- `tempura.wasm` gains three additive exports, `tpr_revision`,
  `tpr_transaction` and `tpr_undo` (29 → 32). `tpr_abiVersion()` stays 1,
  the transaction adds nothing to any blob, and every export before them is
  where it was.
- `tempura.wasm` gains one more additive export,
  `tpr_exportScoreOrigins` (32 → 33), the companion to
  `tpr_exportScoreMap`. It shares the map zone, adds the `'TPOR'` blob
  (version 1), and leaves `'TPMP'`'s bytes and `tpr_abiVersion()` at 1.

### Editing

- **Positions written against a landmark move by their offset.** A `retime`,
  `quantize`, `nudge` or `stretch` on a form whose `:at` is a relation
  (`(start close -1b)`, `(end chorus)`, `(at-cue accent)`) writes the relation
  with the offset that lands where the operation asked, and never replaces it
  with a literal. A written offset keeps its unit; one that was omitted is
  gained only when the move needs it, in beats while that is at most three
  decimal digits and otherwise in ticks.
- **A landmark's move leaves its dependents' text alone.** Moving a section or
  a cue is a `retime` or a `resize` on it; every form written against it follows
  at load. A plan that would strand a relation where the document could not
  resolve it is refused with the loader's own code, before anything is written.
- **A section keeps the closing it was written with.** `resize` writes `:dur` on
  a `:dur` section, a new position on a literal `:until`, and an offset on a
  relational `:until` — it no longer writes a `:dur` beside a `:until`, which
  the schema forbids. A `retime` moves the start and leaves `:until` where it
  was written. A plan that would close a section before it opens is
  `bounds_reversed`.
- **A `(place …)` is a selectable target** (`"kinds": ["place"]`): it moves by
  its `:at` as any relation-positioned form does, `resize` sets its `:repeat`,
  and `remove` takes it out.
- **`retarget` re-points relations at another landmark.**
  `{"op":"retarget","sel":{"lanes":["zoom"]},"to":"wide"}` gives every relation
  the selection reaches a new landmark and changes nothing else about it: the
  edge stays, the offset is carried as written, and only the landmark's name
  token is replaced — inside a formula lane's `:expr` too, so the expression
  around it keeps every byte. An optional `"edge"` narrows it to relations of
  one edge. It is refused, before anything is written, when the landmark is not
  there (`edit_reference_dangling`, a new code), when the rewrite would put the
  landmarks on a circle (`reference_cycle`), when a relation could not land
  where the document resolves it, or when a section would close before it opens.
- **A copy keeps the relation it was written with.** `duplicate` no longer
  flattens a relation-positioned form to a literal: the copy sits on the same
  landmark, its offset carrying the displacement, so moving the landmark moves
  the copy too.
- **A formula lane's origins are asked like any other relation.** A plan that
  would strand a `(since (start wide 4b))` where it could not land is refused
  with the loader's code, as a stranded keyframe is.
- **An address can pass through a keyword.** A plan's path may name a keyword's
  value (`["expr",1,0,0]`, `[1,"at",0]`), as SJON's own path grammar does; every
  existing plan is spelled exactly as it was.
- **`rename` follows every reference.** A section's `:name` and a cue's `:id`
  change on the declaration and on the landmark token of every relation naming
  it — a section's `:until`, a keyframe's `:at`, a formula lane's `:expr` — by
  replacing the token alone, so every offset and every byte around it stands. A
  lane's name reaches the `(bind :lane …)` of every placement, a phrase's the
  `(place :phrase …)`, a target's the `(bind :target …)`.
- **A cue is renamed by its `:id`.**
  `{"op":"rename","what":"cue","from":"accent","to":"downbeat"}` renames the
  landmark an `(at-cue …)` lands on. The display `:name` is prose and is never
  touched, and a cue with no `:id` is not renameable.
- **A rename onto a taken name is refused.** `edit_name_taken` (a new code) is
  said at the form that holds the name, wherever the loader makes a name
  unique: a section's `:name`, a cue's `:id`, a lane's `:name` (across the
  timeline's lanes, and among one phrase's), a phrase's `:name`, an anchor's
  `:id`, and a section against a pass-through scene. A lane's `:target` is not
  unique and is not asked.
- **`remove` is refused while references remain.** A section or a cue that
  relations the plan would leave behind still name is not deleted out from
  under them: `edit_reference_in_use` (a new code) says how many, and names the
  first in document order. A reference whose own form goes in the same plan does
  not count.
- **`reorder` moves a declaration.**
  `{"op":"reorder","what":"section","name":"close","after":"chorus"}` moves a
  `(section …)` root to stand directly after another section's (`"before"` for
  directly before); nothing resolves differently, and the exporter prints the
  scenes in the new order. Already in that place is `edit_range_empty`. The
  root travels as its value, so a comment inside it or on the lines that lead
  it is lost — said with `edit_trivia_lost` (a new code, a warning). The same
  warning says when the moved declaration comes to stand under the comment that
  led the one it lands in front of, which the splice hands to it.
- **Several operations are one transaction.**
  `tempura edit DOC --ops '<json array>'` applies them in order, each
  planned over the document the one before it produced and reopened from its
  own text, and writes the document only if every step's opens clean. A step
  that cannot go through stops the whole transaction with that step's
  diagnostics, and nothing is written. `{"op":"rename","what":"section","from":"close","to":"intake"}`
  followed by
  `{"op":"reorder","what":"section","name":"intake","after":"chorus"}`
  is the Tide plan's third row in one command: the second operation names a
  section the first one made. `--select` and `--dry-run` belong to `--op`
  alone. In the package `applyTransaction(ops, { revision })` is the same
  call, and answers what `apply()` answers.
- **A document has a revision, and a stale plan is refused.** A document's
  revision is the SHA-256 of its bytes, 64 lowercase hex characters that any
  host can compute without tempura. A plan carries the revision it was made
  against and is committed against no other: `plan_stale` (a new code) names
  both revisions and the document stands. `--expect REV` asks that the
  document be at a revision before anything is planned; an action list
  handed back to `tpr_apply` as `{"revision": …, "actions": […]}` is held to
  the same, while a bare array commits as it always has. In the package
  `revision()` names it and `plan()` reports it beside the actions, for a
  host that hands the pair back as `apply({ revision, actions })`.
- **Undo, one revision-checked step.** `--record PATH` writes what a
  committed transaction remembers — the two revisions, the operations and the
  document as it was — and `tempura edit DOC --undo RECORD` puts that
  document back only while the document is still the one the transaction
  left; otherwise the answer is `plan_stale` and nothing is written. A record
  whose text does not hash to its revision is refused as corrupt. In the
  package `undo()` takes the last committed transaction back the same way.
  There is no stack: one step back per transaction.

## 0.1.0 — 2026-10-25

tempura is the family's timeline core: one SJON document, `(timeline …)`, is the
authoritative arrangement of a piece in musical time, and `.mid` / `.it` files
are read as values and written back deterministically around it. It is a pure
function; it never plays anything. It exports the pacer score that does.

This is the first release. It reaches the E3 freeze; E4 and E5 are not part of
it.

### Surfaces

- **CLI** — `tempura <verb> FILE`: `dump`, `build`, `export`, `validate`,
  `inspect`, `timeline`, `export-score`, `inline`, `edit`, `at`,
  `check-residue`. Exit `0` clean, `1` input errors, `2` usage, `3` resource
  failure. `--help` is the option list.
- **Zig** — the public module (`src/root.zig`, imported as `tempura`) with the
  document, time, SMF, IT, edit, export and residue parts. Minimum Zig 0.16.0.
- **wasm / npm** — `tempura.wasm` (wasm32-freestanding, `ReleaseSmall`,
  `rdynamic`) and the ESM package `@mr_hugo/tempura` with generated TypeScript
  declarations. Node 20 or newer. Subpaths: `@mr_hugo/tempura`,
  `@mr_hugo/tempura/ops`, `@mr_hugo/tempura/blobs`,
  `@mr_hugo/tempura/tempura.wasm`.

The four frozen surfaces are unchanged from E3 and remain append-only:
`Diag.Code` ordinals, the residue payloads, the three wasm blobs (`'TPTL'`,
`'TPPH'`, `'TPDG'`), and the `tpr_*` export set.

### Dependency

SJON **1.5.0**, pinned by immutable archive at its peeled commit
`eb63b3fc4765795062943b5c731aa9bba36264ce`:

```
https://git.hugodaniel.com/releases/sjon/archive/eb63b3fc4765795062943b5c731aa9bba36264ce.tar.gz
sha256 package hash: sjon-1.5.0-QUbZyz2SdgClKGQFDvenzv0dXMEtBXbqxzsWEmQLmV12
```

A clean clone needs no `../SJON` checkout. Consumed with `plugin-exec = false`.

### Verification

`tools/zt verify` passes: 1024/1024 Zig tests, 137/137 `node --test` tests with
zero skips, all 87 corpus cases, the CLI goldens, generated-docs drift, schema
drift, the wasm size budget (1,416,572 bytes against the 1,491,224-byte
ceiling), and the landing and position-map proofs. `tools/zt audit-diagnostics`
reports 91/92 codes covered, 1 pending, 0 missing. `tools/zt fuzz` passes
887/887 tests. See `docs/plans/evidence/release-0.1.0/`.

### Known limits

- **Conformance oracle:** with `openmpt123` 0.8.9 every committed `.it` case
  loads; with `midicsv` 1.1 every committed `.mid` case round-trips except
  `smf-smpte`, whose SMPTE division `csvmidi` refuses (an oracle limitation —
  tempura reads SMPTE per OpenMPT's rule and never writes it). The OpenMPT wiki
  IT cases are not fetched because their pins in
  `conformance/fetch_wiki_cases.sh` are still `TODO`.
- **Manual tag gates:** `conformance/CHECKLIST.md` has measured loads and
  playback for libopenmpt and Schism Tracker, but no tracker or DAW re-save
  survival result, no Impulse Tracker 2.14/DOSBox run, and no DAW import run.
  Residue survival remains measured, never promised.
- **`smf-smpte`:** reading is covered; SMPTE is converted to an equivalent
  PPQ and the writer never emits SMPTE.
- **Query and formula lanes** are not representable in a `.mid` or `.it`; they
  ride in the residue alone (`residue_only`).
- E4/E5 work (studio pane, transport display, payload kind beyond the reserved
  `TMPU`, pattern-by-section, vector lanes, the page, the musicians' leg) is
  not included.

### Licence

CC0-1.0. Third-party provenance is in `THIRD_PARTY_NOTICES.md`.
