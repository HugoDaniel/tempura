// Shared structural types for tempura's public API.
//
// JSDoc-only: this module emits no runtime values (`export {}` makes it a
// module so the typedefs are importable). `tsc` emits them into
// `types/types.d.ts` for published consumers.
//
// Convention (pacer's): decoded, consumer-facing values are read once per
// call and meant to be read, not mutated. Ticks are `bigint` — the grid
// is `i64` on TPQ = 46 126 080 per quarter note, and a bar of a long
// piece leaves the double's exact range.

export {};

/**
 * One derived tempo segment: where it starts, and the three numbers the
 * seconds↔ticks projection is computed from.
 * @typedef {object} TimelineSegment
 * @property {bigint} tick Where the segment begins.
 * @property {number} us Microseconds per quarter note.
 * @property {number} ticksPerSecond The projection's slope.
 * @property {number} startSeconds `seconds(tick)` at the segment's start — exact by construction.
 */

/**
 * One derived meter segment. `firstBar` and `beatsBefore` are the
 * cumulative counts at its start, so a host names a bar or a beat
 * without walking the table.
 * @typedef {object} TimelineMeter
 * @property {bigint} tick
 * @property {bigint} firstBar
 * @property {bigint} beatsBefore
 * @property {number} n Beats per bar.
 * @property {number} d The beat's note value (4 = a quarter).
 */

/**
 * The bar table's shape. The table itself is not on the wire — it is one
 * `i64` per bar up to `:length` — and is recomputed from `meters`.
 * @typedef {object} TimelineBars
 * @property {number} count
 * @property {bigint} lastStart
 */

/**
 * A named window, in ticks. Windows may overlap.
 * @typedef {object} TimelineSection
 * @property {string} name
 * @property {bigint} at
 * @property {bigint} dur
 * @property {'dur' | 'until' | 'until_relation'} endKind How it closes:
 *   `:dur` (or the default length), a literal `:until`, or a relational one.
 */

/**
 * A named point, in ticks. Cues come back in DOCUMENT order, which is
 * not tick order.
 * @typedef {object} TimelineCue
 * @property {string} name
 * @property {bigint} at
 * @property {string | null} id The `:id` an `(at-cue …)` lands on, or
 *   null. The key is always present.
 */

/**
 * One relation that resolved, in `Derived.relations`' document order:
 * every section's start then end relation, every cue's `:at` relation,
 * then every content slot a relation placed.
 * @typedef {object} TimelineRelation
 * @property {bigint} tick Where the relation landed.
 * @property {'section_start' | 'section_end' | 'cue' | 'note' | 'keyframe' | 'clip' | 'placement' | 'origin_from' | 'origin_until'} owner What it positions.
 * @property {'start' | 'end' | 'at-cue'} edge Which edge of the landmark it
 *   lands on, spelled as the document's own head.
 * @property {'section' | 'cue'} landmark What it names.
 * @property {'timeline' | 'phrase'} scope Where the positioned thing lives.
 * @property {{value: number, unit: 'q' | 't' | 'bar' | 'b' | 's' | 'f'} | null} offset
 *   The offset as it was written — value and unit — or null when none was
 *   written or its unit is one this glue does not know.
 * @property {number} ownerIndex Landmarks: the section's / cue's index in
 *   document order; content: the lane's index in `Timeline.lanes`
 *   (inside its phrase when `scope` is `'phrase'`).
 * @property {number | null} itemIndex Content only: the item's index
 *   among its own kind on that lane; null for landmarks.
 * @property {number | null} phraseIndex The phrase's index in the
 *   document when `scope` is `'phrase'`; null otherwise.
 * @property {number} landmarkIndex The named section's / cue's index in
 *   document order.
 * @property {[number, number]} form The relation form's byte span.
 * @property {[number, number]} target The landmark token's byte span.
 * @property {[number, number] | null} offsetSpan The offset token's byte
 *   span; null when none was written.
 */

/**
 * One lane, indexed rather than expanded: what it is, how much it holds,
 * and where it reaches. The content itself never crosses the boundary —
 * a host that needs the notes reads the document.
 * @typedef {object} TimelineLane
 * @property {string} name
 * @property {'notes' | 'curve' | 'query' | 'formula' | 'events'} kind
 * @property {boolean} bound Whether the content came from an anchor rather than the document.
 * @property {number} onsets
 * @property {number} steps
 * @property {bigint} firstTick First onset, or 0 when the lane has none.
 * @property {bigint} lastTick Last onset, or 0 when the lane has none.
 * @property {number | null} placement Which `(place …)` derived this lane; null for a declared lane.
 * @property {number | null} binding Which bind of that placement; null for a declared lane.
 * @property {string | null} target The pacer target this lane writes; null for a declared lane
 *   (a host reads the document for a declared lane's `:target`).
 * @property {'packet' | 'age' | null} output An events bind's `:output`; null for every other lane.
 */

/**
 * The derivation, decoded from the `'TPTL'` blob.
 * @typedef {object} Timeline
 * @property {bigint} length
 * @property {number} loopSeconds
 * @property {'loop' | 'hold'} end What happens at `:length`.
 * @property {boolean} integral Whether the map took the exact integer path.
 * @property {TimelineSegment[]} segments
 * @property {TimelineMeter[]} meters
 * @property {TimelineBars} bars
 * @property {TimelineSection[]} sections
 * @property {TimelineCue[]} cues
 * @property {TimelineLane[]} lanes
 * @property {TimelineRelation[]} relations Always present; empty for a
 *   document that resolved no relation.
 */

/**
 * The tracker position under an Impulse Tracker conductor.
 * @typedef {object} OrderRow
 * @property {number} order
 * @property {number} row
 * @property {bigint} tickInRow
 */

/**
 * Where the playhead is, decoded from the `'TPPH'` blob.
 * @typedef {object} Playhead
 * @property {'tick-overflow' | 'non-finite-time' | null} refused Non-null when
 *   the clock was one no map can answer for; every other field is then zero or null.
 * @property {bigint} tick
 * @property {bigint} bar
 * @property {bigint} beat
 * @property {bigint} subTicks Ticks past the beat.
 * @property {number} secondsIntoBar
 * @property {number[]} sectionIds Indexes into {@link Timeline.sections}, in document order.
 * @property {number | null} prevCue Index into {@link Timeline.cues}.
 * @property {number | null} nextCue
 * @property {OrderRow | null} orderRow Null unless an IT anchor conducts.
 */

/**
 * One diagnostic, decoded from the `'TPDG'` blob.
 * @typedef {object} Diagnostic
 * @property {'document' | 'derivation' | 'operation'} stage Which producer raised it.
 * @property {'error' | 'warning' | 'info'} severity
 * @property {number} code `Diag.Code`'s ordinal — append-only from E3.
 * @property {number} start Byte offset into what the producer read.
 * @property {number} end
 * @property {string} message
 */

/**
 * What a lifecycle call answers: the raw status, whether it is clean,
 * and the report.
 * @typedef {object} LoadResult
 * @property {boolean} ok Status 0 — loaded, and nothing is wrong with it.
 * @property {0 | 1 | 2 | 3} status 0 ok, 1 diagnostics, 2 bad call, 3 out of memory.
 * @property {ReadonlyArray<Diagnostic>} diagnostics
 */

/**
 * What `plan` answers: the actions as `Plan.text()` spells them (a JSON
 * array, one action per line), why it refused when it did, and the
 * revision of the document the plan was made against.
 * @typedef {object} PlanResult
 * @property {string} actions `''` when nothing was planned.
 * @property {ReadonlyArray<Diagnostic>} diagnostics
 * @property {string | null} revision 64 lowercase hex characters — the
 *   SHA-256 of `Tempura.text` when the plan was made, the same string
 *   `revision()` answers. Null when nothing was planned. Hand it back with
 *   the actions (`apply({ revision, actions })`) and the list is refused
 *   with `plan_stale` if the document has moved since.
 */

/**
 * A plan `plan()` handed back, WITH the revision it was made at: what
 * `apply()` takes so a list shown to an author is committed only against
 * the document it was planned over.
 * @typedef {object} HandedList
 * @property {string} [revision] 64 lowercase hex characters, as
 *   `PlanResult.revision` gave it. Omitted, the list commits the way a bare
 *   array does.
 * @property {string | ReadonlyArray<object>} actions `PlanResult.actions`
 *   as it came, or the same list as an array.
 */

/**
 * Which native format a build writes.
 * @typedef {'mid' | 'it'} Kind
 */

/**
 * The subdivisions `snap` offers: `q4` is a quarter … `q32` a
 * thirty-second, and `beat` and `bar` are the meter's own lines.
 * @typedef {'q4' | 'q8' | 'q12' | 'q16' | 'q32' | 'bar' | 'beat'} SnapGrid
 */

/**
 * One position map record: a byte span into the score text, and the
 * document span (or spans, when the exporter merged sources) it came
 * from. Both pairs are half-open `[start, end)` byte offsets.
 * @typedef {object} PositionMapEntry
 * @property {[number, number]} text
 * @property {Array<[number, number]>} doc
 */

/**
 * The position map of one score, decoded from the `'TPMP'` blob: one
 * entry per emitted position, in emission order. The text spans index
 * the exact string `exportScore()` hands back under the same options;
 * the document spans index `Tempura.text`.
 * @typedef {object} PositionMap
 * @property {PositionMapEntry[]} entries
 */

/**
 * Where a placed write came from. A `(place …)`'s own form names its
 * `placement`; a `(bind …)` names its `placement` and `binding`; a
 * placement's content names `placement`, `binding`, `child` and `repeat`;
 * a legacy clip's own form and content name `clip`, its index on its lane,
 * and its content `child` and `repeat` too. No object carries both a
 * `placement` and a `clip`.
 * @typedef {object} OriginPlacement
 * @property {number} [placement] The `(place …)`'s index in the document.
 * @property {number} [binding] The `(bind …)`'s index in that placement.
 * @property {number} [clip] A legacy clip's index on its lane.
 * @property {number} [child] The item's index among its kind on the phrase lane.
 * @property {number} [repeat] Which play of the phrase put it there.
 */

/**
 * One write's contributing span: what it is, the edge it lands on when it
 * is one of the four relation roles, and where a placement/clip put it.
 * @typedef {object} OriginContribution
 * @property {[number, number]} span
 * @property {string} role
 * @property {'start' | 'end' | 'at-cue' | null} edge
 * @property {OriginPlacement} [origin]
 */

/**
 * One origin end as the companion reports it: the tick it landed on, its
 * edge, the relation's form/target/offset spans and the declaration.
 * @typedef {object} OriginLandmark
 * @property {bigint} tick
 * @property {'start' | 'end' | 'at-cue'} edge
 * @property {[number, number]} form
 * @property {[number, number]} target
 * @property {[number, number] | null} offset
 * @property {[number, number]} declaration
 */

/**
 * One formula lane origin the export lowered.
 * @typedef {object} OriginRecord
 * @property {number} lane Index into `Doc.lanes`.
 * @property {'since' | 'progress'} kind
 * @property {'clamp' | 'extend' | null} outside A `progress` origin's
 *   rule; `null` for a `since`, which has one landmark and no window.
 * @property {OriginLandmark} from
 * @property {OriginLandmark | null} until
 */

/**
 * The versioned companion to the position map, decoded from `'TPOR'`:
 * one write per mapped position that has something to say (its `entry`
 * indexes `PositionMap.entries` from the same export), and every formula
 * lane origin the export lowered.
 * @typedef {object} ScoreOrigins
 * @property {Array<{entry: number, contributions: OriginContribution[]}>} writes
 * @property {OriginRecord[]} origins
 */

/**
 * `exportScore`'s switches — plan 10's four, as booleans.
 * @typedef {object} ScoreOptions
 * @property {boolean} [velocity] A sibling `<lane>-vel` track per notes lane.
 * @property {boolean} [easeLinear] Print a bound curve lane's steps as ramps, not stairs.
 * @property {boolean} [noHints] Ignore every easing hint.
 * @property {boolean} [sectionMarkers] Carried for the CLI's one options struct.
 */

/**
 * The tempura.wasm export surface (the `tpr_*` ABI). Modeled explicitly
 * so the glue type-checks against the boundary instead of reaching
 * through `any`; the `Tempura` constructor casts `instance.exports` once.
 * @typedef {object} TempuraExports
 * @property {WebAssembly.Memory} memory
 * @property {() => number} tpr_abiVersion
 * @property {() => number} tpr_docPtr
 * @property {() => number} tpr_docCap
 * @property {() => number} tpr_filePtr
 * @property {() => number} tpr_fileCap
 * @property {() => number} tpr_opPtr
 * @property {() => number} tpr_opCap
 * @property {() => number} tpr_textPtr
 * @property {() => number} tpr_outPtr
 * @property {() => number} tpr_outCap
 * @property {() => number} tpr_timelinePtr
 * @property {() => number} tpr_mapPtr
 * @property {() => number} tpr_mapCap
 * @property {() => number} tpr_playheadPtr
 * @property {() => number} tpr_diagPtr
 * @property {() => number} tpr_diagLen
 * @property {(len: number) => number} tpr_load
 * @property {(kind: number, len: number) => number} tpr_loadFile
 * @property {(len: number) => number} tpr_attachAnchor
 * @property {() => number} tpr_text
 * @property {() => number} tpr_timeline
 * @property {(seconds: number) => number} tpr_at
 * @property {(tick: bigint) => number} tpr_atTick
 * @property {(tick: bigint, grid: number, swing: number) => bigint} tpr_snap
 * @property {(len: number) => number} tpr_plan
 * @property {(len: number) => number} tpr_apply
 * @property {() => number} tpr_revision
 * @property {(len: number) => number} tpr_transaction
 * @property {() => number} tpr_undo
 * @property {(flags: number) => number} tpr_exportScore
 * @property {(flags: number) => number} tpr_exportScoreMap
 * @property {(flags: number) => number} tpr_exportScoreOrigins
 * @property {(kind: number) => number} tpr_build
 */

/**
 * A selection: which lanes, which ticks, which kinds, which keys. Every
 * field is optional and an omitted one means "every". A selection that
 * names lanes is about lane CONTENT, so it never reaches the sections,
 * cues and placements, which are roots.
 * @typedef {object} Selection
 * @property {string[]} [lanes]
 * @property {[bigint | number, bigint | number]} [range] Half-open `[from, to)`,
 *   in ticks — a BigInt like every other tick here, or a number when the
 *   caller knows it is small. `ops.sel` narrows it for JSON.
 * @property {Array<'note' | 'keyframe' | 'clip' | 'section' | 'cue' | 'place'>} [kinds]
 * @property {number[]} [keys] MIDI keys, 0..127.
 */
