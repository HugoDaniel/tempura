// The five packed blobs `tempura.wasm` writes, decoded with one
// `DataView` pass each. Mirror of `src/TprAbi.zig`, which is the format's
// definition and its native test; read that header for the layouts.
//
//   'TPTL' (out) — the derivation: tempo segments, meters, the bar
//                  table's shape, sections, cues, the lane index, cue
//                  ids, section ends and the relations that resolved
//   'TPPH' (out) — one playhead record, or the guard that refused it
//   'TPMP' (out): the position map of the score, one record per
//                  emitted position with its document spans
//   'TPOR' (out) — the versioned companion to 'TPMP': what each span of
//                  a mapped position is, what placed it, and every
//                  formula lane origin the export lowered
//   'TPDG' (out) — diagnostics, pacer's 'PACD' layout with tempura's
//                  `Diag.Code` ordinals and three severities
//
// Ticks are BigInt: the grid is `i64` on TPQ = 46 126 080 per quarter
// note, and a bar of a long piece leaves the double's exact range.
//
// Every decoder takes bytes (a `Uint8Array` — copy it out of wasm memory
// if you mean to keep it, since the buffer detaches when memory grows)
// and returns plain objects. A blob whose magic or version this glue
// does not know is a throw, never a wrong answer; a TLV section it does
// not know is skipped by its length, which is what makes the stream
// forwards compatible.

/** `"TPTL"` read little-endian. */
export const TIMELINE_MAGIC = 0x4c545054;
export const TIMELINE_VERSION = 1;
/** `"TPPH"` read little-endian. */
export const PLAYHEAD_MAGIC = 0x48505054;
export const PLAYHEAD_VERSION = 1;
/** `"TPMP"` read little-endian. */
export const MAP_MAGIC = 0x504d5054;
export const MAP_VERSION = 1;
/** `"TPOR"` read little-endian. */
export const ORIGINS_MAGIC = 0x524f5054;
export const ORIGINS_VERSION = 1;
/** `"TPDG"` read little-endian. */
export const DIAGS_MAGIC = 0x47445054;
export const DIAGS_VERSION = 1;

const TIMELINE_HEADER_LEN = 32;
const SECTION_HEADER_LEN = 8;
const SEGMENTS_ID = 0x47455354; // 'TSEG'
const SEGMENT_REC_LEN = 32;
const METERS_ID = 0x54454d54; // 'TMET'
const METER_REC_LEN = 32;
const BARS_ID = 0x52414254; // 'TBAR'
const SECTIONS_ID = 0x43455354; // 'TSEC'
const CUES_ID = 0x45554354; // 'TCUE'
const LANES_ID = 0x4e414c54; // 'TLAN'
const LANE_REC_LEN = 32;
const CUE_IDS_ID = 0x44494354; // 'TCID'
const SECTION_ENDS_ID = 0x444e4554; // 'TEND'
const SECTION_END_REC_LEN = 8;
const RELATIONS_ID = 0x4c455254; // 'TREL'
const RELATION_REC_LEN = 64;
const RELATIONS_PAYLOAD_PREFIX_LEN = 8;
const PLACEMENTS_ID = 0x434c5054; // 'TPLC'
const PLACEMENT_REC_LEN = 16;
const PLACEMENTS_PAYLOAD_PREFIX_LEN = 8;

const PLAYHEAD_LEN = 80;

const MAP_HEADER_LEN = 12;
const MAP_RECORD_LEN = 12;
const MAP_SPAN_LEN = 8;

const ORIGINS_HEADER_LEN = 16;
const ORIGIN_CONTRIBUTION_LEN = 28;
const ORIGIN_RECORD_LEN = 104;

const DIAGS_HEADER_LEN = 12;
const DIAG_RECORD_LEN = 16;

/** Mirror of `TimeMap.End` (array index = wire ordinal). */
const END_BEHAVIOURS = /** @type {const} */ (['loop', 'hold']);
/** Mirror of `TprAbi.Refusal`; index 0 means "not refused". */
const REFUSALS = /** @type {const} */ ([null, 'tick-overflow', 'non-finite-time']);
/** Mirror of `TprAbi.Stage`. */
const STAGES = /** @type {const} */ (['document', 'derivation', 'operation']);
/** Mirror of `Diag.Severity`. */
const SEVERITIES = /** @type {const} */ (['error', 'warning', 'info']);
/** Mirror of `TprAbi.RelOwner` — what a relation positions. */
const RELATION_OWNERS = /** @type {const} */ ([
  'section_start',
  'section_end',
  'cue',
  'note',
  'keyframe',
  'clip',
  'placement',
  'origin_from',
  'origin_until',
]);
/** Mirror of `Relations.Edge` — which edge of a landmark a relation lands
 * on, spelled as the document's own head. */
const RELATION_EDGES = /** @type {const} */ (['start', 'end', 'at-cue']);
/** Mirror of `Pos.Unit` — the unit a relation's offset was written with. */
const POSITION_UNITS = /** @type {const} */ (['q', 't', 'bar', 'b', 's', 'f']);
/** Mirror of `TprAbi.RelLandmark` — what a relation names. */
const RELATION_LANDMARKS = /** @type {const} */ (['section', 'cue']);
/** Mirror of `TprAbi.RelScope` — where the positioned thing lives. */
const RELATION_SCOPES = /** @type {const} */ (['timeline', 'phrase']);
/** Mirror of a `'TEND'` record's kind byte. */
const SECTION_END_KINDS = /** @type {const} */ (['dur', 'until', 'until_relation']);
/** Mirror of a `'TPLC'` record's output byte. */
const PLACEMENT_OUTPUTS = /** @type {const} */ ([null, 'packet', 'age']);
/** Mirror of `export/score.zig`'s `Role` — what a contribution's span is.
 * APPEND-ONLY, like every enum on this boundary. */
const ORIGIN_ROLES = /** @type {const} */ ([
  'none',
  'tempo',
  'meter',
  'cue',
  'section',
  'lane',
  'note',
  'keyframe',
  'clip',
  'event',
  'placement',
  'binding',
  'relation',
  'landmark_token',
  'offset',
  'landmark',
]);
/** Mirror of `Doc.Origin.Kind`. */
const ORIGIN_KINDS = /** @type {const} */ (['since', 'progress']);
/** Mirror of `Doc.Origin.Outside`. */
const ORIGIN_OUTSIDES = /** @type {const} */ (['clamp', 'extend']);

/** Mirror of `Doc.LaneKind`; exported so a test's own decoder can use it. */
export const LANE_KINDS = /** @type {const} */ (['notes', 'curve', 'query', 'formula', 'events']);

const decoder = new TextDecoder();

/** @typedef {import('./types.js').Timeline} Timeline */
/** @typedef {import('./types.js').Playhead} Playhead */
/** @typedef {import('./types.js').Diagnostic} Diagnostic */
/** @typedef {import('./types.js').PositionMap} PositionMap */
/** @typedef {import('./types.js').ScoreOrigins} ScoreOrigins */

/**
 * Check a blob's frame: long enough, the right magic, a version this
 * glue knows. Returns a `DataView` over it.
 *
 * @param {Uint8Array} bytes
 * @param {number} magic
 * @param {number} version
 * @param {number} minLen
 * @param {string} what
 * @returns {DataView}
 */
function frame(bytes, magic, version, minLen, what) {
  if (bytes.length < minLen) {
    throw new Error(`tempura: ${what} blob is ${bytes.length} bytes, too short to be one`);
  }
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (dv.getUint32(0, true) !== magic) throw new Error(`tempura: corrupt ${what} blob (magic)`);
  const got = dv.getUint32(4, true);
  if (got !== version) {
    throw new Error(`tempura: ${what} blob is version ${got}, this glue reads ${version}`);
  }
  return dv;
}

/**
 * Decode a `'TPTL'` blob — what `tpr_timeline()` wrote.
 *
 * The bar TABLE is not on the wire: `bars` carries how many there are
 * and where the last one starts, and the rest is recomputed from the
 * meter map (each segment names its first bar and its own bar length).
 * See `src/TprAbi.zig`'s header for why.
 *
 * @param {Uint8Array} bytes
 * @returns {Timeline}
 */
export function decodeTimeline(bytes) {
  const dv = frame(bytes, TIMELINE_MAGIC, TIMELINE_VERSION, TIMELINE_HEADER_LEN, 'timeline');

  /** @type {Timeline} */
  const out = {
    length: dv.getBigInt64(8, true),
    loopSeconds: dv.getFloat64(16, true),
    end: END_BEHAVIOURS[dv.getUint8(24)] ?? 'hold',
    integral: dv.getUint8(25) !== 0,
    segments: [],
    meters: [],
    bars: { count: 0, lastStart: 0n },
    sections: [],
    cues: [],
    lanes: [],
    relations: [],
  };

  // The relation sections are index-parallel to 'TSEC' and 'TCUE' and
  // ride after 'TLAN', so what they say is attached once the stream has
  // been walked. Empty when the module predates them.
  /** @type {Array<string | null>} */
  const cueIds = [];
  /** @type {Array<'dur' | 'until' | 'until_relation'>} */
  const sectionEnds = [];

  // The section stream: TLV frames walked to the buffer's end. Dispatch
  // the known ids and skip the rest by length, so a blob from a newer
  // module decodes minus what it added.
  let off = TIMELINE_HEADER_LEN;
  while (off + SECTION_HEADER_LEN <= bytes.length) {
    const id = dv.getUint32(off, true);
    const plen = dv.getUint32(off + 4, true);
    const body = off + SECTION_HEADER_LEN;
    if (id === SEGMENTS_ID) {
      const count = dv.getUint32(body, true);
      for (let i = 0, p = body + 4; i < count; i++, p += SEGMENT_REC_LEN) {
        out.segments.push({
          tick: dv.getBigInt64(p, true),
          us: dv.getFloat64(p + 8, true),
          ticksPerSecond: dv.getFloat64(p + 16, true),
          startSeconds: dv.getFloat64(p + 24, true),
        });
      }
    } else if (id === METERS_ID) {
      const count = dv.getUint32(body, true);
      for (let i = 0, p = body + 4; i < count; i++, p += METER_REC_LEN) {
        out.meters.push({
          tick: dv.getBigInt64(p, true),
          firstBar: dv.getBigInt64(p + 8, true),
          beatsBefore: dv.getBigInt64(p + 16, true),
          n: dv.getUint8(p + 24),
          d: dv.getUint8(p + 25),
        });
      }
    } else if (id === BARS_ID) {
      out.bars = { count: dv.getUint32(body, true), lastStart: dv.getBigInt64(body + 8, true) };
    } else if (id === SECTIONS_ID) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 16, true);
        out.sections.push({
          name: decoder.decode(bytes.subarray(p + 20, p + 20 + nameLen)),
          at: dv.getBigInt64(p, true),
          dur: dv.getBigInt64(p + 8, true),
          endKind: 'dur',
        });
        p += 20 + nameLen;
      }
    } else if (id === CUES_ID) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 8, true);
        out.cues.push({
          name: decoder.decode(bytes.subarray(p + 12, p + 12 + nameLen)),
          at: dv.getBigInt64(p, true),
          id: null,
        });
        p += 12 + nameLen;
      }
    } else if (id === LANES_ID) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 2, true);
        out.lanes.push({
          name: decoder.decode(bytes.subarray(p + LANE_REC_LEN, p + LANE_REC_LEN + nameLen)),
          kind: LANE_KINDS[dv.getUint8(p)] ?? 'notes',
          bound: dv.getUint8(p + 1) !== 0,
          onsets: dv.getUint32(p + 4, true),
          steps: dv.getUint32(p + 8, true),
          firstTick: dv.getBigInt64(p + 12, true),
          lastTick: dv.getBigInt64(p + 20, true),
          placement: null,
          binding: null,
          target: null,
          output: null,
        });
        p += LANE_REC_LEN + nameLen;
      }
    } else if (id === CUE_IDS_ID) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const idLen = dv.getUint16(p, true);
        const id = idLen === 0 ? null : decoder.decode(bytes.subarray(p + 4, p + 4 + idLen));
        cueIds.push(id);
        p += 4 + idLen;
      }
    } else if (id === SECTION_ENDS_ID) {
      const count = dv.getUint32(body, true);
      for (let i = 0, p = body + 4; i < count; i++, p += SECTION_END_REC_LEN) {
        sectionEnds.push(SECTION_END_KINDS[dv.getUint8(p)] ?? 'dur');
      }
    } else if (id === PLACEMENTS_ID) {
      const count = dv.getUint32(body, true);
      let p = body + PLACEMENTS_PAYLOAD_PREFIX_LEN;
      // 'TPLC' rides per placement lane in 'TLAN' order, and those are
      // the LAST lanes: the declared ones come first.
      const first = out.lanes.length - count;
      for (let i = 0; i < count; i++) {
        const targetLen = dv.getUint16(p + 12, true);
        const lane = out.lanes[first + i];
        if (lane) {
          lane.placement = dv.getUint32(p, true);
          lane.binding = dv.getUint32(p + 4, true);
          lane.output = PLACEMENT_OUTPUTS[dv.getUint8(p + 8)] ?? null;
          lane.target = decoder.decode(
            bytes.subarray(p + PLACEMENT_REC_LEN, p + PLACEMENT_REC_LEN + targetLen),
          );
        }
        p += PLACEMENT_REC_LEN + targetLen;
      }
    } else if (id === RELATIONS_ID) {
      const count = dv.getUint32(body, true);
      const start = body + RELATIONS_PAYLOAD_PREFIX_LEN;
      for (let i = 0, p = start; i < count; i++, p += RELATION_REC_LEN) {
        const unit = POSITION_UNITS[dv.getUint8(p + 12)];
        // No offset written, or one in a unit this glue does not know (a
        // newer module's): there is nothing to describe either way.
        const offset = unit === undefined ? null : { value: dv.getFloat64(p + 16, true), unit };
        const itemIndex = dv.getUint32(p + 28, true);
        const phraseIndex = dv.getUint32(p + 32, true);
        out.relations.push({
          tick: dv.getBigInt64(p, true),
          owner: RELATION_OWNERS[dv.getUint8(p + 8)] ?? 'section_start',
          edge: RELATION_EDGES[dv.getUint8(p + 9)] ?? 'start',
          landmark: RELATION_LANDMARKS[dv.getUint8(p + 10)] ?? 'section',
          scope: RELATION_SCOPES[dv.getUint8(p + 11)] ?? 'timeline',
          offset,
          ownerIndex: dv.getUint32(p + 24, true),
          itemIndex: itemIndex === 0xffffffff ? null : itemIndex,
          phraseIndex: phraseIndex === 0xffffffff ? null : phraseIndex,
          landmarkIndex: dv.getUint32(p + 36, true),
          form: [dv.getUint32(p + 40, true), dv.getUint32(p + 44, true)],
          target: [dv.getUint32(p + 48, true), dv.getUint32(p + 52, true)],
          offsetSpan:
            offset === null ? null : [dv.getUint32(p + 56, true), dv.getUint32(p + 60, true)],
        });
      }
    }
    off = body + plen;
  }
  cueIds.forEach((id, i) => {
    const cue = out.cues[i];
    if (cue) cue.id = id;
  });
  sectionEnds.forEach((kind, i) => {
    const section = out.sections[i];
    if (section) section.endKind = kind;
  });
  return out;
}

/**
 * Decode a `'TPPH'` record — what `tpr_at()` / `tpr_atTick()` wrote.
 *
 * `refused` is non-null exactly when the clock was one no map can
 * answer for (a NaN, an infinity, a value past the tick ceiling); every
 * other field is then zero or null.
 *
 * @param {Uint8Array} bytes
 * @returns {Playhead}
 */
export function decodePlayhead(bytes) {
  const dv = frame(bytes, PLAYHEAD_MAGIC, PLAYHEAD_VERSION, PLAYHEAD_LEN, 'playhead');
  const flags = dv.getUint8(48);
  const sectionCount = dv.getUint16(50, true);
  /** @type {number[]} */
  const sectionIds = [];
  for (let i = 0; i < sectionCount; i++) {
    sectionIds.push(dv.getUint32(PLAYHEAD_LEN + i * 4, true));
  }
  return {
    refused: REFUSALS[dv.getUint8(49)] ?? null,
    tick: dv.getBigInt64(8, true),
    bar: dv.getBigInt64(16, true),
    beat: dv.getBigInt64(24, true),
    subTicks: dv.getBigInt64(32, true),
    secondsIntoBar: dv.getFloat64(40, true),
    sectionIds,
    prevCue: flags & 1 ? dv.getUint32(52, true) : null,
    nextCue: flags & 2 ? dv.getUint32(56, true) : null,
    orderRow:
      flags & 4
        ? {
            order: dv.getUint32(60, true),
            row: dv.getUint32(64, true),
            tickInRow: dv.getBigInt64(72, true),
          }
        : null,
  };
}

/**
 * Decode a `'TPMP'` blob, what `tpr_exportScoreMap()` wrote.
 *
 * One entry per emitted position, in emission order. `text` is a
 * `[start, end]` byte span into the score text `tpr_exportScore()` handed
 * back under the same flags; `doc` is an array of `[start, end]` byte
 * spans into the document text (`Tempura.text`), one per document node
 * the position came from, several when the exporter's arithmetic merged
 * sources. Turn a doc span into an edit-engine address with SJON's
 * `sjon_address_of_span` over that text.
 *
 * @param {Uint8Array} bytes
 * @returns {PositionMap}
 */
export function decodeMap(bytes) {
  const dv = frame(bytes, MAP_MAGIC, MAP_VERSION, MAP_HEADER_LEN, 'map');
  const count = dv.getUint32(8, true);
  /** @type {Array<{text: [number, number], doc: Array<[number, number]>}>} */
  const entries = [];
  let off = MAP_HEADER_LEN;
  for (let i = 0; i < count; i++) {
    const text = /** @type {[number, number]} */ ([
      dv.getUint32(off, true),
      dv.getUint32(off + 4, true),
    ]);
    const docCount = dv.getUint32(off + 8, true);
    off += MAP_RECORD_LEN;
    /** @type {Array<[number, number]>} */
    const doc = [];
    for (let j = 0; j < docCount; j++) {
      doc.push([dv.getUint32(off, true), dv.getUint32(off + 4, true)]);
      off += MAP_SPAN_LEN;
    }
    entries.push({ text, doc });
  }
  return { entries };
}

/**
 * Decode a `'TPOR'` blob, what `tpr_exportScoreOrigins()` wrote: the
 * versioned companion to the position map.
 *
 * `writes[].entry` indexes `decodeMap()`'s `entries` from the SAME export,
 * so a host that walks the map looks its write up by entry. A write's
 * contribution says what its span is (`role`, plus `edge` on the four
 * relation roles) and, when a placement or legacy clip produced it,
 * `origin`: `{ placement }` for a `(place …)`'s own form, `{ placement,
 * binding }` for a `(bind …)`, `{ placement, binding, child, repeat }` for
 * a placement's content, or `{ clip, child, repeat }` for a legacy clip's.
 * `origins` is one record per formula-lane origin the export lowered: the
 * lane, the kind and its outside rule (`null` for a `since`, which has no
 * window), and each end's resolved tick, edge, the relation's three spans
 * and the landmark's declaration span. Every span indexes the document
 * text (`Tempura.text`), exactly like 'TPMP''s `doc` spans.
 *
 * @param {Uint8Array} bytes
 * @returns {ScoreOrigins}
 */
export function decodeOrigins(bytes) {
  const dv = frame(bytes, ORIGINS_MAGIC, ORIGINS_VERSION, ORIGINS_HEADER_LEN, 'origins');
  const writeCount = dv.getUint32(8, true);
  const originCount = dv.getUint32(12, true);
  /** @type {Array<{entry: number, contributions: Array<import('./types.js').OriginContribution>}>} */
  const writes = [];
  /** @type {Array<import('./types.js').OriginRecord>} */
  const origins = [];
  let off = ORIGINS_HEADER_LEN;
  for (let i = 0; i < writeCount; i++) {
    const entry = dv.getUint32(off, true);
    const count = dv.getUint32(off + 4, true);
    off += 8;
    /** @type {Array<import('./types.js').OriginContribution>} */
    const contributions = [];
    for (let j = 0; j < count; j++) {
      const role = ORIGIN_ROLES[dv.getUint8(off + 8)] ?? 'none';
      const edgeByte = dv.getUint8(off + 9);
      const place = optionalOrdinal(dv.getUint32(off + 12, true));
      const bind = optionalOrdinal(dv.getUint32(off + 16, true));
      const child = optionalOrdinal(dv.getUint32(off + 20, true));
      const repeat = optionalOrdinal(dv.getUint32(off + 24, true));
      /** @type {import('./types.js').OriginContribution} */
      const c = {
        span: /** @type {[number, number]} */ ([
          dv.getUint32(off, true),
          dv.getUint32(off + 4, true),
        ]),
        role,
        edge: edgeByte === 0xff ? null : (RELATION_EDGES[edgeByte] ?? null),
      };
      if (place !== null) {
        // "No binding" does not by itself make a clip: a `(place …)`'s own
        // form carries its index and no binding, exactly as a legacy
        // clip's content carries the clip's index and no binding. The two
        // roles that NAME a placement are what tell them apart.
        const namesPlacement = bind !== null || role === 'placement' || role === 'binding';
        /** @type {import('./types.js').OriginPlacement} */
        const origin = namesPlacement
          ? bind === null
            ? { placement: place }
            : { placement: place, binding: bind }
          : { clip: place };
        if (child !== null) origin.child = child;
        if (repeat !== null) origin.repeat = repeat;
        c.origin = origin;
      }
      contributions.push(c);
      off += ORIGIN_CONTRIBUTION_LEN;
    }
    writes.push({ entry, contributions });
  }
  for (let i = 0; i < originCount; i++) {
    const at = off;
    const hasUntil = dv.getUint8(at + 6) !== 0;
    const kind = ORIGIN_KINDS[dv.getUint8(at + 4)] ?? 'since';
    origins.push({
      lane: dv.getUint32(at, true),
      kind,
      // Only a `progress` has a window, so only one has an outside rule.
      // The wire byte is the enum's ordinal either way; a `since` answers
      // null, because the document said nothing.
      outside: kind === 'progress' ? (ORIGIN_OUTSIDES[dv.getUint8(at + 5)] ?? 'clamp') : null,
      from: landmarkAt(dv, at + 8),
      until: hasUntil ? landmarkAt(dv, at + 56) : null,
    });
    off += ORIGIN_RECORD_LEN;
  }
  return { writes, origins };
}

/**
 * A wire ordinal with 0xffffffff as "absent".
 * @param {number} value
 * @returns {number | null}
 */
function optionalOrdinal(value) {
  return value === 0xffffffff ? null : value;
}

/**
 * One `'TPOR'` landmark at `at`: tick, edge and four spans.
 * @param {DataView} dv
 * @param {number} at
 */
function landmarkAt(dv, at) {
  /** @param {number} off @returns {[number, number]} */
  const span = (off) => [dv.getUint32(at + off, true), dv.getUint32(at + off + 4, true)];
  const offset = span(32);
  return {
    tick: dv.getBigInt64(at, true),
    edge: RELATION_EDGES[dv.getUint8(at + 8)] ?? 'start',
    form: span(16),
    target: span(24),
    offset: offset[0] === 0 && offset[1] === 0 ? null : offset,
    declaration: span(40),
  };
}

/**
 * Decode a `'TPDG'` blob — what every verb that can complain wrote.
 *
 * An EMPTY buffer means nothing has been written to the zone yet (an
 * instance with nothing loaded), not that a blob is malformed: it
 * decodes to no diagnostics. Spans are byte offsets into whatever the
 * producer read — the document's text for a load, the file's bytes for a
 * dump — and the message says which.
 *
 * @param {Uint8Array} bytes
 * @returns {Diagnostic[]}
 */
export function decodeDiagnostics(bytes) {
  if (bytes.length === 0) return [];
  const dv = frame(bytes, DIAGS_MAGIC, DIAGS_VERSION, DIAGS_HEADER_LEN, 'diagnostics');
  const count = dv.getUint32(8, true);
  /** @type {Diagnostic[]} */
  const out = [];
  let off = DIAGS_HEADER_LEN;
  for (let i = 0; i < count; i++) {
    const msgLen = dv.getUint32(off + 12, true);
    out.push({
      stage: STAGES[dv.getUint8(off)] ?? 'document',
      severity: SEVERITIES[dv.getUint8(off + 1)] ?? 'error',
      code: dv.getUint16(off + 2, true),
      start: dv.getUint32(off + 4, true),
      end: dv.getUint32(off + 8, true),
      message: decoder.decode(
        bytes.subarray(off + DIAG_RECORD_LEN, off + DIAG_RECORD_LEN + msgLen),
      ),
    });
    off += DIAG_RECORD_LEN + msgLen;
  }
  return out;
}
