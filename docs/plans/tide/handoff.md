# Tide — handoff

The implementation record of [README.md](README.md), 13 December 2026: what
tempura answers for Tide, through which versioned surfaces, as tested — and
what it does not. It is for Animader, which owns the rest of the chain.

## Ownership

As the brief states it, and as this work kept it: **Tempura** owns musical
relationships, event schedules, placements, bindings and export. **Pacer**
owns trigger evaluation. **Animader** owns root aggregation, picture binding,
playback and cross-tool packed comparisons at every host sample. Nothing here
binds a picture, aggregates a root or plays anything. The implementation
used no Animader checkout; the gate on `main` reads its manifests, and says
what it found under "Integration" below.

## Tested revisions

| What | Revision |
|---|---|
| tempura | base `7c7aac9`; on `main` as `539b04a` (Pacer 0.3.0 compatibility), `2a4c9bf` (the wasm size ceiling), `70f0551` (Tide), and two commits that change no code: the handoff and status notes, and the sibling results measured on `main` |
| Pacer | `@mr_hugo/pacer` 0.3.0 at `782bbfe`, `pacer.wasm` sha256 `5f6449aae818b84897eea478d6ded3acb6f1fe6197d314872500a29e862158a9`; its manifest mirrored verbatim in `schema/pacer.sjon`; a development-only dependency (`npm/tempura/pacer-pin.json`) |
| SJON | 1.5.0 at `eb63b3fc` (`build.zig.zon`) |
| Animader | `c489e66`, the source of [absolute/](absolute/) |
| Toolchain | Zig 0.16.0, Node v26.15.0 |

## Run it

```sh
tools/zt verify                      # the repository gate
node docs/plans/tide/check.mjs       # the four absolute documents and 32 musical probes
node docs/plans/tide/accept.mjs      # the acceptance below, native and wasm, through pacer.wasm
node docs/plans/tide/edits.mjs       # the three edits and the undo, on their own
node docs/plans/tide/age-proof.mjs   # the scalar age alone: [DOCUMENT] [EDIT]
```

`TEMPURA` points at another CLI. `TIDE_SCRATCH` names a directory to leave the
rebuilt documents in; by default they are made in a scratch directory and
removed, on every run, with nothing cached.

## The acceptance, as run

Every case is made, loaded, exported by the CLI and by `tempura.wasm` (one
text from `(transport ` on), held to its absolute twin by resolved positions,
ordered writers and easing, folded through the real `pacer.wasm` at every
exact probe and one tick before, on and after every edge, and checked for the
packet-only regression (no `:output` spelled). The driver that answered is
named by its sha256 beside the pin.

| Edit | Camera settles | Launches | Pullback | Formation changes | Age probes |
|---|---|---|---|---|---|
| baseline | 23 | 23, 31, 39 | 24–28 | 30.5, 38.5 | 60 |
| alternate (chorus start only → 26) | 25 | 25, 33, 41 | 26–30 | 32.5, 40.5 | 56 |
| repeat-2 (repeat only → 2) | 23 | 23, 31 | 24–28 | 30.5, 38.5 | 56 |
| rename-close (Close → Intake, reordered) | 23 | 23, 31, 39 | 24–28 | 30.5, 38.5 | 50 |
| proposed, and its three edits by the edit engine | the same four rows, each equal to its twin | | | | |

`node docs/plans/tide/accept.mjs` printed `accept: 8 passed, 0 failed`.

The brief's sentences, out of the driver:

- For the moved cut, at 24b `stageLook=0, hitAge=0, seaBeat=25,
  jumpPacket.w=-1`; at 26b `1, 2, 27, 1`.
- With two repeats, age 9 and recall 1 at 40b.
- Close renamed to Intake, every reference retargeted, its declaration
  reordered after chorus, every value preserved — one transaction whose
  second operation names what the first made. Undo restores the document the
  transaction started from, byte for byte; a stale undo is refused with
  `plan_stale` and writes nothing; and the undone document, rebuilt by a new
  process and a fresh instance, prints the baseline's score again.

The scalar age, on every proposed case's own document with the bind
`(bind :lane launch :target jumpAge :output age :idle -1)`:

- `jumpAge` is `jumpPacket.w` **bit for bit** at every probe, in four seek
  orders — ascending, descending (backward seeks), shuffled, and a direct
  seek (a fresh driver whose first evaluation is the probe) — one tick
  before, on and after each onset and each edge of the cut.
- It is `-1` before the first onset, `0` at every onset, and keeps counting
  after the final one: exactly 13 at 52b under `:end hold` with the tempo
  map, where it stays.

The repository gate on the same tree, 13 December 2026 — run first in a
worktree with no sibling repository beside it, then again on `main`'s own
checkout, where the siblings are:

| Gate | Result |
|---|---|
| `tools/zt verify` | exit 0 both times — all 1227 Zig tests on `main` (1225 in the worktree, where the 2 sibling cross-checks have nothing to check against and skip, loudly), all 122 corpus cases, the CLI goldens, the generated language page, the landing and position-map proofs, lint clean, `tempura.wasm` at 1,586,566 bytes against a ceiling of 1,745,223 |
| `node --test` in `npm/tempura` | 210 of 210 |
| `tools/zt audit-diagnostics` | `Covered: 117/118  Pending: 1  Missing: 0` (the pending one predates Tide) |
| `tools/zt fuzz` | exit 0 — 1088 passed, 2 skipped (in the worktree) |
| `biome check`, `tsc --noEmit` | clean |
| `node docs/plans/tide/accept.mjs` | `accept: 8 passed, 0 failed` — on both checkouts |

## What a host reads

### Resolution: the timeline blob

`'TPTL'` keeps `TIMELINE_VERSION` 1 and gains four TLV sections after
`'TLAN'`. A decoder that predates them skips each by length; a document with
none of them encodes to exactly the bytes it always did. The layout is
defined once, in the header of `src/TprAbi.zig`.

| Section | Says |
|---|---|
| `'TCID'` | each cue's `:id`, index-parallel to `'TCUE'` (`id_len 0` is a cue with none) |
| `'TEND'` | how each section closes — by `:dur`, by a literal `:until`, or by a relational one — index-parallel to `'TSEC'` |
| `'TREL'` | one 64-byte record per relation that resolved: the tick it landed on; its owner (`section_start`, `section_end`, `cue`, `note`, `keyframe`, `clip`, and the appended `placement`, `origin_from`, `origin_until`); its edge (`start`, `end`, `at-cue`); the landmark it names and the index of the form that declares it; the offset's value and unit; and the spans of the relation form, the landmark's token and the offset token |
| `'TPLC'` | the placement lanes: the `(place …)`'s index, the `(bind …)`'s, the target, and the output (`packet` or `age`) |

In the package, `Tempura#timeline()` decodes them: `sections[].endKind`,
`cues[].id`, one `relations` list, and on a placement lane its `placement`,
`binding`, `target` and `output`. `tempura timeline --json` says the same
facts in its own spelling: `until_relation` on a section, `at_relation` on a
cue and on a placement lane, a `relations` array on a lane whose items or
origins are relation-positioned (an origin's with `part` `from` or `until`).

### Origins: the companion to the position map

The position map is untouched — its bytes, its JSON and every golden of it.
Beside it, a versioned companion says what each contributing span **is**, and
for a placed write which placement, binding, phrase child and repeat put it
there.

- Blob `'TPOR'`, version 1, written by `tpr_exportScoreOrigins(flags)` into
  the map zone, with the same flags as the map it companions. Layout, in the
  same header: a contribution is 28 bytes (a span, a role, an edge, and
  `place`, `bind`, `child`, `repeat` with `0xffffffff` for absent); an origin
  record is 104 bytes; both ends of an origin carry the tick, the edge, the
  spans of the relation form, the landmark's token and the offset, and the
  span of the form that declares the landmark.
- Package: `Tempura#exportScoreOrigins()` answers
  `{ writes, origins }`; `decodeOrigins(bytes)` in
  `@mr_hugo/tempura/blobs` is the same reader for a host that drives the
  `tpr_*` exports itself.
- CLI: `tempura export-score DOC -o SCORE --map --origins` writes
  `SCORE.origins` beside the score and `SCORE.map` (stderr for a stdout
  score). A write's `entry` indexes that same invocation's map.

```json
{"version":1,
 "writes":[
   {"entry":24,"contributions":[
      {"span":[1391,1405],"role":"event",
       "origin":{"placement":0,"binding":0,"child":0,"repeat":0}},
      {"span":[1581,1750],"role":"placement","origin":{"placement":0}},
      {"span":[1605,1623],"role":"relation","edge":"start"},
      {"span":[1612,1618],"role":"landmark_token","edge":"start"},
      {"span":[1619,1622],"role":"offset","edge":"start"},
      {"span":[375,416],"role":"landmark","edge":"start"},
      {"span":[1636,1707],"role":"binding",
       "origin":{"placement":0,"binding":0}}]}],
 "origins":[
   {"lane":1,"kind":"since","outside":null,
    "from":{"tick":369008640,"edge":"at-cue","form":[623,636],
            "target":[631,635],"declaration":[188,228]},
    "until":null}]}
```

How to read it:

- A write is present exactly when some contribution is labelled. Role `none`
  is a span the exporter does not label (an events idle key); it rides only
  beside a labelled one. The transport's points and a pass-through root have
  no companion record.
- Roles, in ordinal order: `none`, `tempo`, `meter`, `cue`, `section`,
  `lane`, `note`, `keyframe`, `clip`, `event`, `placement`, `binding`,
  `relation`, `landmark_token`, `offset`, `landmark`. Append-only.
- An `origin` object names a **placement** for the `(place …)`'s own form
  (`{placement}`), a `(bind …)` (`{placement, binding}`) and a placement's
  content (`{placement, binding, child, repeat}`); it names a **clip** for a
  legacy clip's own form (`{clip}`, its index on its lane) and content
  (`{clip, child, repeat}`). No object carries both. "No binding" alone does
  not make a clip — a placement's own form has none either.
- An origin record is one per `(since …)` or `(progress …)` the export
  lowered, never one for an origin it refused. `outside` is a `progress`'s
  rule and `null` for a `since`, which has no window.

On the design input: 38 map entries, 34 companion writes, 3 origin records
(`call-time` from the cue `call` at 8b, `hit-time` from `accent` at 24b,
`sea-time` from the section `close` at 16b).

### Editing

Every operation is a pure function of a document and an ask; nothing mutates
a model. What Tide adds:

- **`retarget`** `{"op":"retarget","sel":{…},"to":"wide"}` re-points every
  relation the selection reaches, replacing the landmark's token alone —
  inside a formula lane's `:expr` too. An optional `"edge"` narrows it.
- **`rename`** follows every reference (a section's `:name`, a cue's `:id`,
  a lane's, a phrase's, a target's). **`reorder`** moves a section's
  declaration after or before another's.
- **`place`** is a selectable kind: it moves by its `:at`, `resize` sets its
  `:repeat`, `remove` takes it out.
- A move of a form written against a landmark rewrites the relation's offset
  and never replaces the relation with a literal; a move of the landmark
  leaves its dependents' text alone.
- **The transaction.** `tempura edit DOC --ops '<json array>'` applies
  operations in order, each planned over the document the one before
  produced and reopened from its own text, and writes only if every step
  opens clean. In the package `applyTransaction(ops, { revision })` is the
  same call and answers what `apply()` answers.
- **The revision.** A document's revision is the SHA-256 of its bytes, 64
  lowercase hex characters. `--expect REV`, `applyTransaction`'s `revision`
  option, and an action list handed back as `{"revision": …, "actions": […]}`
  are each refused with `plan_stale` against any other document.
- **Undo.** `--record PATH` writes what a committed edit remembers; `--undo
  RECORD` puts that document back only while the document is still the one
  the edit left. `Tempura#undo()` does the same for the last committed
  transaction. One level; no stack, no redo.

Ticks in `--op` JSON are tempura grid ticks (TPQ 46,126,080; one beat of 4/4
is 46,126,080).

## Sample exports

- [expected/](expected/) — the absolute twins: Pacer text exported from
  [absolute/](absolute/) by tempura 0.1.0. The proposal's export equals
  `baseline`'s, and each edit's its own, by resolved positions, ordered
  writers, easing and folded values (not by bytes: cue comments and
  equivalent expressions differ).
- `src/cli/testdata/export-score-relations.txt`,
  `export-score-place.txt` (packet only), `export-score-place-age.txt` (the
  scalar age, under a header naming pacer 0.3.0), `export-score-origins.txt`
  (origins lowered), `export-score-map.txt`.
- Corpus cases, each with its echo, playhead answers and score in
  `expected.sjon`: `corpus/tide-*` (the four edits, and the transaction's
  document), `corpus/place-*`, `corpus/relations-*`, `corpus/origins-*`, and
  the Tide edits `corpus/edit-{place-repeat,rename,rename-cue,rename-section,reorder,resize-until,retarget,retime-landmark,retime-relation,remove-referenced}`.
- CLI goldens `src/cli/testdata/edit-tide-*.txt`,
  `timeline-json-place.txt`, `timeline-json-relations.txt`.

## Diagnostics

Twenty-six codes, appended to `Diag.Code` at 92–117. Every ordinal before
them is where it was.

| Code | Name | Severity | Said at |
|---|---|---|---|
| 92 | `bounds_reversed` | error | a section whose end lands before its start |
| 93 | `offset_unsupported` | error | the offset token: `bar`, `s`, `f`, or a beat offset crossing a meter change |
| 94 | `relation_invalid` | error | a malformed relation, or one where no relation may be written |
| 95 | `reference_cycle` | error | each relation on a cycle, the message naming the path |
| 96 | `reference_unresolved` | error | a relation whose landmark exists but never settled |
| 97 | `reference_dangling` | error | inside a formula lane's `:expr`, a landmark no form declares |
| 98 | `origin_invalid` | error | a `(since …)` or `(progress …)` that is not one |
| 99 | `origin_span` | error | a progress window that does not open before it closes |
| 100 | `origin_unsupported` | error | an origin with no exact lowering in this score |
| 101 | `lane_children_mixed` | error | a child that disagrees with its lane's `:kind` |
| 102 | `events_lane_unplaced` | error | an `events` lane at the timeline's root |
| 103 | `bind_lane_missing` | error | a bind naming a lane the phrase does not declare |
| 104 | `bind_lane_count` | error | a lane nothing binds, or one bound to the same target twice |
| 105 | `bind_lane_kind` | error | a bind on a computed lane |
| 106 | `bind_output_invalid` | error | `:output` or `:idle` missing where an events bind needs it, or written where it does not belong |
| 107 | `bind_arity_mismatch` | error | an `:idle` that is not its target's arity (an age on a non-scalar target included) |
| 108 | `event_output_unsupported` | error | `:output age` against a mirrored pacer manifest without it |
| 109 | `place_writer_conflict` | error | the later of two writers that would fight over one target |
| 110 | `event_schedule_empty` | warning | an events lane with no onset that survives quantization |
| 111 | `event_collision` | warning | events of one placement merged onto one pacer tick |
| 112 | `edit_reference_dangling` | error | a `retarget` to a landmark that is not there |
| 113 | `edit_reference_in_use` | error | a `remove` that would strand references |
| 114 | `edit_name_taken` | error | a `rename` onto a name another form holds |
| 115 | `edit_trivia_lost` | warning | a `reorder` that loses or takes a comment |
| 116 | `plan_stale` | error | a plan, an expectation or a record against another revision |
| 117 | `expansion_limit` | error | a clip or a placement that would place over 1,048,576 items on one lane |

A landmark no form declares outside an expression stays SJON's own
`not_cross_ref`; tempura says nothing beside it.

## Limits, each an answer rather than a guess

- **Offsets.** `q`, `t` and `b` resolve across any tempo change inside one
  meter and round once. A `bar`, `s` or `f` offset, a beat offset whose
  landing crosses a meter change, and a relation inside a phrase are
  refused, at the token.
- **Origins.** An origin lowers exactly only where pacer's `beat` is the
  musical beat throughout. A score on the seconds fallback, or one whose
  meter changes the length of a beat, refuses the lane with
  `origin_unsupported` rather than emit a score that carries an unlowered
  origin.
- **A `:repeat` is bounded before anything is placed.** It has no maximum,
  and the tick grid's ceiling is too far away to be the bound:
  `:repeat 4000000000` of an eight-beat phrase in a sixteen-beat piece let
  twenty-four million repeats land — three gigabytes to derive, and an out
  of memory in the wasm. A clip or a placement that would place over
  1,048,576 items on one lane now places nothing there and says
  `expansion_limit`. Nothing a document can spell literally is near the
  line.
- **A score with a scalar age needs pacer 0.3.0 or newer**, and its header
  says so. A packet-only export spells no `:output` and loads on 0.2.0.

## Integration, as far as tempura's gate reaches

The work was done in a worktree with no sibling repository beside it, where
three legs of the gate say so and skip. On `main`'s own checkout, after the
merge, all three ran for real and passed:

- **The manifest is the Pacer checkout's.** `schema/pacer.sjon` matches
  `../pacer/schema/pacer.sjon` byte for byte (sha256 `cebd0689…` on both).
- **No head collides with a sibling vocabulary.** Against the two sibling
  manifests on that machine — pngine's and Animader's data schema — with
  Tide's new global heads `start`, `end`, `at-cue`, `place`, `bind` and
  `event` among those checked.
- **Animader's manifests compose with tempura's, with zero diagnostics.**
  `bridge`, `machine`, `piece`, `session` and `world` at `c489e66`, the
  revision [absolute/](absolute/) came from, preload beside the timeline
  vocabulary.

That is where tempura's own gate stops. What it does not reach:

- Nothing in Animader *consumes* `'TCID'`, `'TEND'`, `'TREL'`, `'TPLC'` or
  `'TPOR'` yet, and root aggregation, picture binding, playback and the
  cross-tool packed comparisons at every host sample were not exercised —
  they are Animader's.
- A machine without those checkouts still skips the two cross-checks,
  loudly; `TEMPURA_ANIMADER` names an Animader checkout for the composition
  one.
- Bars, elapsed units and variable-meter traversal in offsets are deferred,
  as the brief defers them, until each is tested on its own.

## Rulings taken, for review

Each of these is a decision the brief left open or that its letter met
awkwardly. Each is one edit to change.

1. **An edited literal position is spelled by plan 03's frozen rule.** A
   `retime` of a literal `:at 24b` to 26 beats writes `26q`, the same tick;
   a relation keeps its own unit (`(start chorus -1b)` stays in beats).
2. **A single operation keeps its old wasm behaviour.** `tpr_apply` installs
   the document an operation produced even when it does not load (status 1),
   as it did before Tide; a transaction is strict, and commits only a
   document that opens clean.
3. **Undo is one level, and its memory outlives the undo.** The wasm
   remembers one committed transaction, replaced by the next; after a
   successful undo a second `undo()` is `plan_stale`, because the document
   is no longer the one the transaction left.
4. **`reorder` travels as a value, which carries no comments.** A comment
   inside the moved form or on the lines that lead it is lost, and a moved
   declaration comes to stand under the comment that led the one it lands in
   front of; both are said with `edit_trivia_lost`.
5. **A phrase lane binds at least once, and to any one target only once.**
   The brief says "exactly once"; the scalar age binds one lane to two
   targets, so the rule is the one that spelling needs.
6. **The resolver lives in `src/time/Relations.zig`**, run once at the end
   of the loader's walk — not in `derive.zig`, which the layering rule keeps
   above the document. The derivation publishes the settled table.
7. **Phrase children are not selectable by the relation operations**: a
   phrase's positions are local and always literal.
8. **Repeats past the piece's `:length` are placed**, as a legacy clip's
   always were; the placement shares the clip's one expansion rule.
9. **"Global keys" is read as a timeline lane's keyframes.** No form by that
   name exists; an `events` lane takes its relation through the `(place …)`
   that places it.
10. **`tempura timeline --json` omits `output` on a lane that is not a
    placement's** (the package answers `null` there), so the golden for a
    document without a placement is byte for byte what it was.
11. **`--select` and `--dry-run` belong to `--op` alone**; with `--ops` or
    `--undo` they are a usage error.
12. **The wasm size ceiling is 1,745,223 bytes**, up from 1,491,224: what
    the whole measures, 1,586,566, plus ten per cent, raised in a commit of
    its own (`2a4c9bf`) with the reason in its message, as the script asks.
