# Tide · Musical relationships and shared placements

Implementation brief · 12 December 2026 · Tempura base `7c7aac9` · **complete on tempura's side 13 December 2026** — see [handoff.md](handoff.md) and the status note at the end

**Goal.** Move one section start from 24b to 26b. The camera, formation changes, launch triggers and return curves follow. The drum stays at 24b, the conductor changes tempo at 16b and the piece ends at 52b. Editing the shared phrase changes all three answers. The first release must work with existing packet triggers.

## Start in this repository

Use Zig 0.16.0 and Node with ES modules. From the Tempura root run

```sh
zig build cli
node docs/plans/tide/check.mjs
```

`TEMPURA` can point to another CLI binary. The local check compares four existing documents with their expected export bodies and cross-checks 32 musical probes against independent rules. It does not evaluate the exported scores. Run `zig build verify` for the repository gate. Tempura pins SJON via `build.zig.zon`. The optional sibling composition test reports a skip without an Animader checkout. Leave that test available for integration through `TEMPURA_ANIMADER`. Do not fetch a demo, renderer or sibling compiler for this task.

| Input | Use |
|---|---|
| [absolute/](absolute/) | Actual Tide timelines from Animader `c489e66`, starting at the Tempura `timeline` root. Baseline, alternate, two repeats, and renamed/reordered Close. Undo restores baseline. |
| [expected/](expected/) | Pacer text exported locally by Tempura 0.1.0. Preserve legacy behavior. The first two comment lines describe the export. |
| [proposed.sjon](proposed.sjon) | Future syntax, intentionally unsupported today. The held selector is explicit here so the fixture works without Animader's picture linker. |
| [score-points.json](score-points.json) and [score-oracle.mjs](score-oracle.mjs) | Original Tide musical probes and independent rules. The name `alternate` means the 26b cut. A source path in the undo description records provenance only. |

The score uses 4/4, 120 QPM up to 16b and 166 thereafter. For beat B, seconds are `B/2` through 16 and `8 + (B-16) × 30/83` thereafter. In this meter one Pacer beat is 180180 ticks. Keep the 100 Hz browser grid outside the resolver.

## Implementation order

Start each slice with a failing focused test. Keep legacy literal positions, music imports, existing clips and old export consumers green throughout.

### 1. Resolve relationships in the timeline

- Add typed literal and relative position alternatives in `schema/tempura.sjon` and `src/doc/`. Preserve units, omitted offsets, IDs, spelling and source spans through parse, print and editing. A cue gets an optional unique `:id`. Imported display names may repeat. Keep SMF/IT anchors unchanged.
- Allow `(start close)`, `(end close -1b)` and `(at-cue accent 0.25b)` on global keys, events, cues, section edges, clips and placements. A section has exactly one of `:dur` or exclusive `:until`. Phrase children stay local. Keep tempo and meter independent.
- Build the conductor first in `src/time/TimeMap.zig`. In `src/time/derive.zig` resolve starts, ends and cue IDs by dependency order with forward references. Resolve once per revision. Return typed ticks, bounds, identities and contributing spans. Reuse this result for edits, queries, native/WASM and export.
- First support signed beat and quarter offsets across tempo changes in a fixed meter. Use checked rational or integer arithmetic and quantize once at the output grid in `src/export/pos.zig`. At 16b, one beat back is 0.5 s and one forward is 30/83 s. Diagnose unsupported meter crossings or units at the offset. Defer bars, elapsed units and variable-meter traversal until separately tested.
- Cover dangling references, duplicates, negative positions, overflow, reversed bounds, mutually dependent cues and cycles through endpoints. Include the dependency path and related spans. Preserve legal overlaps, gaps and zero-length sections.

### 2. Lower origins and make them editable

Support `(since (start chorus))` as signed musical beats and `(progress (start close) (end close) :outside clamp)` with explicit `clamp` or `extend`. Reject zero or reversed progress spans. In this meter the first lowers to `(- beat 24)`. Preserve compound expression structure and global writers before and after windows. A pickup precedes the cut. Diagnose any map with no exact lowering.

In `src/edit/`, test moving the anchor, editing just an offset, resizing a duration, preserving a fixed endpoint, retargeting, renaming dependents and refusing stale operations or deletion with unresolved references. Undo in one revision-checked transaction. Reopen from serialized source. Preserve existing position maps and expose extra origin roles in a versioned companion result.

### 3. Add events and one shared placement

- Add `events` with point children `(event :at 0b)`. Reject pitch, velocity, duration and mixed children. Preserve notes and queries. Keep visual events in document round-trips and explain omissions on music-only export. Update derived indexes, playhead and `src/TprAbi.zig` compatibly.
- Implement `place` and `bind` as in the proposal. Each local lane must bind exactly once. Resolve by name. Check kind, target, idle arity, repeat count and expansion limits before allocation. Reject conflicting held writers from separate new placements. Keep legacy ordered writers legal.
- Expand in document order, then binding order. Repeats extend one track per binding. Keep easing and only reset where keys specify. Merge coincident onsets after quantization, preserving their origins and reporting collisions. Expose placement, binding, phrase child and repeat index for each emitted write.
- In `src/export/lanes.zig` emit the global idle writer `[0 -1 0 -1]` followed by the normal vector trigger. Before the first onset the idle writer wins. An empty schedule emits only idle with a diagnostic. At the final onset the packet phase holds 1 while component four continues aging.
- Defer `:target jumpAge :output age :idle -1` until Pacer advertises the scalar projection. Then emit a scalar idle track followed by an explicit age trigger. Refuse an unsupported target runtime. Coordinate the mirrored schema and pin update separately. The current `npm/tempura/pacer-pin.json` names a 0.1.0 development test driver. Keep that distinction visible when reporting compatibility.

## Acceptance and handoff

| Edit | Camera settles | Launches | Pullback | Formation changes |
|---|---|---|---|---|
| Original | 23 | 23, 31, 39 | 24–28 | 30.5, 38.5 |
| Chorus start only → 26 | 25 | 25, 33, 41 | 26–30 | 32.5, 40.5 |
| Original, repeat only → 2 | 23 | 23, 31 | 24–28 | 30.5, 38.5 |

For the moved cut, require `stageLook=0, hitAge=0, seaBeat=25, jumpPacket.w=-1` at 24b and `1, 2, 27, 1` at 26b. With two repeats, require age 9 and recall 1 at 40b. Rename Close to Intake, retarget references, reorder its declaration and preserve values. Undo and rebuild without a cache.

Compare the proposed export to the absolute twin by resolved positions, ordered writers, easing and folded values. Extra cue labels and equivalent expressions can change the text. Cover the tick before, on and after each edge. Use exact discrete values and the fixture's `5e-5` continuous tolerance. Test native and WASM results. Hand Animader the versioned resolution and origin interface, sample exports, diagnostics, tested revisions and remaining skips. Animader owns root aggregation, picture binding, playback and cross-tool packed comparisons at every host sample.

## Risks and open questions

The first risk is accidentally gating global pickups by a scene. The second is losing origins during repeat expansion. Test both before adding shorthand. If the pinned SJON schema cannot represent a required union, isolate a minimal schema case and report it separately.

## Status — 13 December 2026

Complete on tempura's side. Every slice above is implemented, and the acceptance runs green on it: `node docs/plans/tide/accept.mjs` prints `accept: 8 passed, 0 failed`, native and wasm, through the published Pacer 0.3.0 driver — the scalar age that §3 deferred until Pacer advertised it is in. The three edited documents are not checked in: the edit engine makes them on every run, and the rename is one transaction whose undo is proven.

- [handoff.md](handoff.md) is the handoff the last paragraph of "Acceptance" asks for: the versioned resolution and origin interfaces, sample exports, the diagnostics, the tested revisions, how far integration is tested and what is left, and the rulings taken for review.
- `accept.mjs` runs the acceptance. `edits.mjs` makes the edits and proves the undo; `age-proof.mjs` proves the scalar age; `kit.mjs` loads the one driver they share. `check.mjs` is as it was.
- `proposed.sjon` is supported syntax now, and is the design input the three edits are made from.
- Nothing in Animader consumes the new surfaces yet. Against the Animader checkout at `c489e66`, on `main`'s own checkout, the composition test ran for real — zero diagnostics — and no head collides with a sibling vocabulary; on a machine without those checkouts both skip loudly (`TEMPURA_ANIMADER` names one).
