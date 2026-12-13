// The three decoders, against blobs the real wasm wrote and against
// blobs built by hand for the cases a document cannot produce on demand
// (an unknown TLV section, a truncated buffer, a wrong magic).
//
// The encoders are pinned natively in `src/TprAbi.zig`; what is under
// test here is that this glue reads the same bytes the same way.

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  DIAGS_MAGIC,
  decodeDiagnostics,
  decodeOrigins,
  decodePlayhead,
  decodeTimeline,
  LANE_KINDS,
  ORIGINS_MAGIC,
  PLAYHEAD_MAGIC,
  TIMELINE_MAGIC,
} from '../src/blobs.js';
import { Tempura } from '../src/index.js';

const fromRoot = (rel) => fileURLToPath(new URL(`../${rel}`, import.meta.url));
const fromRepo = (rel) => fileURLToPath(new URL(`../../../${rel}`, import.meta.url));
const wasmBytes = readFileSync(fromRoot('tempura.wasm'));

/** The raw bytes of a zone, copied out so a later call cannot move them. */
const zone = (t, ptrFn, len) =>
  new Uint8Array(t.exports.memory.buffer, t.exports[ptrFn](), len).slice();

test('the magics are the four-character codes read little-endian', () => {
  const le = (magic) =>
    String.fromCharCode(magic & 0xff, (magic >> 8) & 0xff, (magic >> 16) & 0xff, magic >>> 24);
  assert.equal(le(TIMELINE_MAGIC), 'TPTL');
  assert.equal(le(PLAYHEAD_MAGIC), 'TPPH');
  assert.equal(le(DIAGS_MAGIC), 'TPDG');
});

test("'TPTL': every list the derivation has, and the bar table's shape", async () => {
  const text = readFileSync(fromRepo('corpus/playhead-sections-cues/doc.sjon'), 'utf8');
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  const tl = decodeTimeline(zone(t, 'tpr_timelinePtr', t.exports.tpr_timeline()));

  assert.equal(tl.end, 'hold');
  assert.equal(typeof tl.integral, 'boolean');
  assert.equal(tl.segments.length, 1);
  assert.equal(tl.segments[0].tick, 0n);
  assert.equal(tl.segments[0].us, 500000);
  assert.equal(tl.segments[0].startSeconds, 0);
  // [3 4] for two bars then [4 4] — the fixture's own meter change.
  assert.deepEqual(
    tl.meters.map((m) => [m.tick, m.n, m.d, m.firstBar]),
    [
      [0n, 3, 4, 0n],
      [276756480n, 4, 4, 2n],
    ],
  );
  assert.equal(tl.bars.count, 5);
  assert.equal(tl.bars.lastStart, 645765120n);
  assert.deepEqual(
    tl.sections.map((s) => s.name),
    ['intro', 'swell', 'outro'],
  );
  assert.deepEqual(
    tl.cues.map((c) => [c.name, c.at]),
    [
      ['the drop', 276756480n],
      ['count in', 46126080n],
    ],
    'cues keep DOCUMENT order, not tick order',
  );
  assert.deepEqual(
    tl.lanes.map((l) => [l.name, l.kind, l.bound, l.onsets, l.steps]),
    [
      ['flash', 'notes', false, 3, 0],
      ['glow', 'curve', false, 0, 3],
    ],
  );
  assert.equal(tl.lanes[0].firstTick, 0n);
  assert.equal(tl.lanes[0].lastTick, 461260800n);
});

test("'TPTL': a document with no sections, cues or lanes omits those sections", async () => {
  const t = await Tempura.load(wasmBytes, '(timeline :length 1bar)\n');
  const tl = decodeTimeline(zone(t, 'tpr_timelinePtr', t.exports.tpr_timeline()));
  assert.deepEqual(tl.sections, []);
  assert.deepEqual(tl.cues, []);
  assert.deepEqual(tl.lanes, []);
  assert.equal(tl.segments.length, 1, 'a tempo segment there always is');
});

test("'TPTL': a section this decoder predates is skipped by its length", () => {
  // Forwards compatibility is the whole point of the TLV stream: a blob
  // from a newer module still decodes, minus what it added.
  const header = new Uint8Array(32);
  const dv = new DataView(header.buffer);
  dv.setUint32(0, TIMELINE_MAGIC, true);
  dv.setUint32(4, 1, true);
  dv.setBigInt64(8, 123n, true);
  dv.setFloat64(16, 1.5, true);
  header[24] = 0; // loop
  header[25] = 1; // integral

  // One unknown section carrying seven bytes, then a real 'TCUE'.
  const unknown = new Uint8Array(8 + 7);
  const udv = new DataView(unknown.buffer);
  udv.setUint32(0, 0x5a5a5a5a, true);
  udv.setUint32(4, 7, true);

  const name = new TextEncoder().encode('late');
  const cue = new Uint8Array(8 + 4 + 12 + name.length);
  const cdv = new DataView(cue.buffer);
  cdv.setUint32(0, 0x45554354, true); // 'TCUE' read LE
  cdv.setUint32(4, 4 + 12 + name.length, true);
  cdv.setUint32(8, 1, true);
  cdv.setBigInt64(12, 99n, true);
  cdv.setUint16(20, name.length, true);
  cue.set(name, 24);

  const blob = new Uint8Array([...header, ...unknown, ...cue]);
  const tl = decodeTimeline(blob);
  assert.equal(tl.length, 123n);
  assert.equal(tl.loopSeconds, 1.5);
  assert.equal(tl.end, 'loop');
  assert.equal(tl.integral, true);
  assert.deepEqual(
    tl.cues.map((c) => [c.name, c.at]),
    [['late', 99n]],
  );
});

test("'TPTL': a wrong magic or version is a throw, not a wrong timeline", () => {
  const blob = new Uint8Array(32);
  const dv = new DataView(blob.buffer);
  dv.setUint32(0, TIMELINE_MAGIC, true);
  dv.setUint32(4, 99, true);
  assert.throws(() => decodeTimeline(blob), /corrupt|version/i);
  dv.setUint32(0, 0xdeadbeef, true);
  dv.setUint32(4, 1, true);
  assert.throws(() => decodeTimeline(blob), /corrupt|magic/i);
  assert.throws(() => decodeTimeline(new Uint8Array(8)), /short|corrupt/i);
});

// ---- the relation sections, built by hand ------------------------------

/** A TLV section with its 8-byte frame, for a blob built by hand. */
function tlv(id, payload) {
  const out = new Uint8Array(8 + payload.length);
  const dv = new DataView(out.buffer);
  dv.setUint32(0, id, true);
  dv.setUint32(4, payload.length, true);
  out.set(payload, 8);
  return out;
}

/** Byte arrays, end to end. */
function joined(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let off = 0;
  for (const part of parts) {
    out.set(part, off);
    off += part.length;
  }
  return out;
}

/**
 * The blob the three new sections are tested on: one section, two cues
 * (one with an id), one lane, then 'TCID', 'TEND' and 'TREL'. Bound by
 * hand because a document cannot produce an every-field record on demand
 * without a very large fixture.
 *
 * @returns {{header: Uint8Array, legacy: Uint8Array, full: Uint8Array}}
 */
function relationSectionsBlob() {
  const header = new Uint8Array(32);
  const hv = new DataView(header.buffer);
  hv.setUint32(0, TIMELINE_MAGIC, true);
  hv.setUint32(4, 1, true);
  hv.setBigInt64(8, 1000n, true);

  const encoder = new TextEncoder();
  const intro = encoder.encode('intro');
  const sec = new Uint8Array(4 + 20 + intro.length);
  const sdv = new DataView(sec.buffer);
  sdv.setUint32(0, 1, true);
  sdv.setBigInt64(4, 0n, true);
  sdv.setBigInt64(12, 480n, true);
  sdv.setUint16(20, intro.length, true);
  sec.set(intro, 24);

  const acc = encoder.encode('acc');
  const nxt = encoder.encode('next');
  const cues = new Uint8Array(4 + 12 + acc.length + 12 + nxt.length);
  const cdv = new DataView(cues.buffer);
  cdv.setUint32(0, 2, true);
  cdv.setBigInt64(4, 100n, true);
  cdv.setUint16(12, acc.length, true);
  cues.set(acc, 16);
  const cue2 = 4 + 12 + acc.length;
  cdv.setBigInt64(cue2, 200n, true);
  cdv.setUint16(cue2 + 8, nxt.length, true);
  cues.set(nxt, cue2 + 12);

  const laneName = encoder.encode('lane');
  const lane = new Uint8Array(4 + 32 + laneName.length);
  const ldv = new DataView(lane.buffer);
  ldv.setUint32(0, 1, true);
  ldv.setUint16(6, laneName.length, true);
  lane.set(laneName, 4 + 32);

  const ids = new Uint8Array(4 + 4 + acc.length + 4);
  const idv = new DataView(ids.buffer);
  idv.setUint32(0, 2, true);
  idv.setUint16(4, acc.length, true);
  ids.set(acc, 8);
  idv.setUint16(8 + acc.length, 0, true);

  const ends = new Uint8Array(4 + 8);
  new DataView(ends.buffer).setUint32(0, 1, true);
  ends[4] = 2; // relational :until

  const rels = new Uint8Array(8 + 2 * 64);
  const rdv = new DataView(rels.buffer);
  rdv.setUint32(0, 2, true);
  // A keyframe on `intro`'s start, -1.5 beats.
  const r0 = 8;
  rdv.setBigInt64(r0, 480n, true);
  rels[r0 + 8] = 4; // keyframe
  rels[r0 + 9] = 0; // start
  rels[r0 + 10] = 0; // section
  rels[r0 + 11] = 0; // timeline
  rels[r0 + 12] = 3; // b
  rdv.setFloat64(r0 + 16, -1.5, true);
  rdv.setUint32(r0 + 24, 0, true);
  rdv.setUint32(r0 + 28, 2, true);
  rdv.setUint32(r0 + 32, 0xffffffff, true);
  rdv.setUint32(r0 + 36, 0, true);
  rdv.setUint32(r0 + 40, 10, true);
  rdv.setUint32(r0 + 44, 26, true);
  rdv.setUint32(r0 + 48, 11, true);
  rdv.setUint32(r0 + 52, 16, true);
  rdv.setUint32(r0 + 56, 17, true);
  rdv.setUint32(r0 + 60, 21, true);
  // A cue positioned by `(at-cue acc)`, no offset written.
  const r1 = r0 + 64;
  rdv.setBigInt64(r1, 240n, true);
  rels[r1 + 8] = 2; // cue
  rels[r1 + 9] = 2; // at-cue
  rels[r1 + 10] = 1; // cue
  rels[r1 + 11] = 0; // timeline
  rels[r1 + 12] = 0xff; // no offset
  rdv.setUint32(r1 + 24, 1, true);
  rdv.setUint32(r1 + 28, 0xffffffff, true);
  rdv.setUint32(r1 + 32, 0xffffffff, true);
  rdv.setUint32(r1 + 36, 0, true);
  rdv.setUint32(r1 + 40, 30, true);
  rdv.setUint32(r1 + 44, 42, true);
  rdv.setUint32(r1 + 48, 37, true);
  rdv.setUint32(r1 + 52, 40, true);

  const legacy = joined(
    header,
    tlv(0x43455354, sec), // 'TSEC'
    tlv(0x45554354, cues), // 'TCUE'
    tlv(0x4e414c54, lane), // 'TLAN'
  );
  return {
    header,
    legacy,
    full: joined(
      legacy,
      tlv(0x44494354, ids), // 'TCID'
      tlv(0x444e4554, ends), // 'TEND'
      tlv(0x4c455254, rels), // 'TREL'
    ),
  };
}

/**
 * The decoder as it stood before 'TCID', 'TEND' and 'TREL': the six
 * legacy sections and a stop at 'TLAN'. The point is not the old code but
 * the old CONTRACT — a section emitted after 'TLAN' must not move an
 * answer a decoder that never sees it gives.
 *
 * @param {Uint8Array} bytes
 */
function decodeThroughLanes(bytes) {
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const out = { sections: [], cues: [], lanes: [] };
  let off = 32;
  while (off + 8 <= bytes.length) {
    const id = dv.getUint32(off, true);
    const plen = dv.getUint32(off + 4, true);
    const body = off + 8;
    if (id === 0x43455354) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 16, true);
        out.sections.push({
          name: new TextDecoder().decode(bytes.subarray(p + 20, p + 20 + nameLen)),
          at: dv.getBigInt64(p, true),
          dur: dv.getBigInt64(p + 8, true),
        });
        p += 20 + nameLen;
      }
    } else if (id === 0x45554354) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 8, true);
        out.cues.push({
          name: new TextDecoder().decode(bytes.subarray(p + 12, p + 12 + nameLen)),
          at: dv.getBigInt64(p, true),
        });
        p += 12 + nameLen;
      }
    } else if (id === 0x4e414c54) {
      const count = dv.getUint32(body, true);
      let p = body + 4;
      for (let i = 0; i < count; i++) {
        const nameLen = dv.getUint16(p + 2, true);
        out.lanes.push({
          name: new TextDecoder().decode(bytes.subarray(p + 32, p + 32 + nameLen)),
          kind: LANE_KINDS[dv.getUint8(p)] ?? 'notes',
          bound: dv.getUint8(p + 1) !== 0,
          onsets: dv.getUint32(p + 4, true),
          steps: dv.getUint32(p + 8, true),
          firstTick: dv.getBigInt64(p + 12, true),
          lastTick: dv.getBigInt64(p + 20, true),
        });
        p += 32 + nameLen;
      }
      break; // stops at the lane index; the relation sections follow it
    }
    off = body + plen;
  }
  return out;
}

test("'TPTL': 'TCID', 'TEND' and 'TREL' decode into ids, end kinds and relations", () => {
  const { full } = relationSectionsBlob();
  const tl = decodeTimeline(full);

  // An id is attached by index; a cue with none still has the key.
  assert.deepEqual(
    tl.cues.map((c) => [c.name, c.id]),
    [
      ['acc', 'acc'],
      ['next', null],
    ],
  );
  assert.deepEqual(
    tl.sections.map((s) => s.endKind),
    ['until_relation'],
  );

  assert.equal(tl.relations.length, 2);
  assert.deepEqual(tl.relations[0], {
    tick: 480n,
    owner: 'keyframe',
    edge: 'start',
    landmark: 'section',
    scope: 'timeline',
    offset: { value: -1.5, unit: 'b' },
    ownerIndex: 0,
    itemIndex: 2,
    phraseIndex: null,
    landmarkIndex: 0,
    form: [10, 26],
    target: [11, 16],
    offsetSpan: [17, 21],
  });
  assert.deepEqual(tl.relations[1], {
    tick: 240n,
    owner: 'cue',
    edge: 'at-cue',
    landmark: 'cue',
    scope: 'timeline',
    offset: null,
    ownerIndex: 1,
    itemIndex: null,
    phraseIndex: null,
    landmarkIndex: 0,
    form: [30, 42],
    target: [37, 40],
    offsetSpan: null,
  });

  // An offset in a unit this glue does not know — a newer module's — is
  // no offset at all: there is nothing true to say about it.
  const newer = Uint8Array.from(full);
  newer[full.length - (8 + 2 * 64) + 8 + 12] = 0xfe;
  assert.equal(decodeTimeline(newer).relations[0].offset, null);
});

test("'TPTL': the relation sections after 'TLAN' leave an older decoder's answer alone", () => {
  // A decoder that stops at 'TLAN' never sees 'TCID', 'TEND' or 'TREL',
  // so the same blob with and without them must answer identically — and
  // the current decoder's legacy fields must be those same answers.
  const { legacy, full } = relationSectionsBlob();
  const old = decodeThroughLanes(legacy);
  assert.deepEqual(decodeThroughLanes(full), old);

  const tl = decodeTimeline(full);
  assert.deepEqual(
    tl.sections.map(({ name, at, dur }) => ({ name, at, dur })),
    old.sections,
  );
  assert.deepEqual(
    tl.cues.map(({ name, at }) => ({ name, at })),
    old.cues,
  );
  // The decoder's legacy lane fields are the old decoder's answers; the
  // placement keys it reads from 'TPLC' are null on a legacy blob.
  assert.deepEqual(
    tl.lanes.map(({ name, kind, bound, onsets, steps, firstTick, lastTick }) => ({
      name,
      kind,
      bound,
      onsets,
      steps,
      firstTick,
      lastTick,
    })),
    old.lanes,
  );
  assert.deepEqual(
    tl.lanes.map((lane) => [lane.placement, lane.binding, lane.target, lane.output]),
    [[null, null, null, null]],
  );
  // …and the legacy blob grows no relation keys into its lists.
  const plain = decodeTimeline(legacy);
  assert.deepEqual(
    plain.cues.map((c) => c.id),
    [null, null],
  );
  assert.deepEqual(plain.relations, []);
});

test("'TPTL': the real blob of a relations document carries every relation", async () => {
  const text = readFileSync(fromRepo('corpus/relations-tide/doc.sjon'), 'utf8');
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  const tl = decodeTimeline(zone(t, 'tpr_timelinePtr', t.exports.tpr_timeline()));

  // Spans are BYTE offsets into the UTF-8 document, so the slices come
  // from the bytes the wasm was handed.
  const doc = new TextEncoder().encode(text);
  const slice = (span) => new TextDecoder().decode(doc.subarray(span[0], span[1]));
  const byteIndex = (needle) => {
    const bytes = new TextEncoder().encode(needle);
    for (let i = 0; i + bytes.length <= doc.length; i++) {
      let hit = true;
      for (let j = 0; j < bytes.length; j++) {
        if (doc[i + j] !== bytes[j]) {
          hit = false;
          break;
        }
      }
      if (hit) return i;
    }
    return -1;
  };

  assert.deepEqual(
    tl.cues.map((c) => c.id),
    ['call', 'accent'],
  );
  assert.deepEqual(
    tl.sections.map((s) => s.endKind),
    ['until_relation', 'until_relation', 'until'],
  );

  const TPQ = 46126080n;
  assert.equal(tl.relations.length, 13);

  // `wide` opens at 0b and closes on `(start close)` at 16b.
  const form = byteIndex(':until (start close)') + ':until '.length;
  assert.deepEqual(tl.relations[0], {
    tick: 16n * TPQ,
    owner: 'section_end',
    edge: 'start',
    landmark: 'section',
    scope: 'timeline',
    offset: null,
    ownerIndex: 0,
    itemIndex: null,
    phraseIndex: null,
    landmarkIndex: 1,
    form: [form, form + '(start close)'.length],
    target: [form + '(start '.length, form + '(start close'.length],
    offsetSpan: null,
  });
  assert.equal(slice(tl.relations[0].form), '(start close)');
  assert.equal(slice(tl.relations[0].target), 'close');

  // The two clips are placed a beat before the chorus opens, and both
  // carry the -1b offset.
  const clips = tl.relations.filter((r) => r.owner === 'clip');
  assert.equal(clips.length, 2);
  for (const clip of clips) {
    assert.equal(clip.tick, 23n * TPQ);
    assert.deepEqual(clip.offset, { value: -1, unit: 'b' });
    assert.equal(clip.itemIndex, 0, 'the first clip on its lane');
    assert.equal(slice(clip.form), '(start chorus -1b)');
    assert.equal(slice(clip.target), 'chorus');
    assert.equal(slice(clip.offsetSpan), '-1b');
  }

  // The tail of `chorus`'s two keys: 48b and 51b on the `rest` lane.
  const tail = tl.relations.filter((r) => r.owner === 'keyframe' && r.tick >= 48n * TPQ);
  assert.deepEqual(
    tail.map((r) => [r.tick, r.itemIndex]),
    [
      [48n * TPQ, 0],
      [51n * TPQ, 1],
    ],
  );
});

test("'TPPH': a position, its cue pair, its section tail and a tracker row", async () => {
  const text = readFileSync(fromRepo('corpus/tempo-three-conductors-it/doc.sjon'), 'utf8');
  const bytes = readFileSync(fromRepo('corpus/tempo-three-conductors-it/song.it'));
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.attachAnchor(bytes).ok, true);

  const at = decodePlayhead(zone(t, 'tpr_playheadPtr', t.exports.tpr_atTick(0n)));
  assert.equal(at.refused, null);
  assert.equal(at.tick, 0n);
  assert.equal(at.bar, 0n);
  assert.equal(at.beat, 0n);
  assert.equal(at.subTicks, 0n);
  assert.equal(at.secondsIntoBar, 0);
  assert.ok(at.orderRow, 'an IT conductor reports a tracker position');
  assert.deepEqual(at.orderRow, { order: 0, row: 0, tickInRow: 0n });
});

test("'TPPH': a refusal carries the guard and no position at all", async () => {
  // `:end loop` wraps in seconds with `@mod`, which keeps a NaN a NaN;
  // `:end hold` CLAMPS with `@min`, which swallows one — so the refusal
  // is a property of the looping document, and the corpus pins it on
  // this same fixture.
  const t = await Tempura.load(
    wasmBytes,
    readFileSync(fromRepo('corpus/loop-wrap-seconds/doc.sjon'), 'utf8'),
  );
  const at = decodePlayhead(zone(t, 'tpr_playheadPtr', t.exports.tpr_at(Number.NaN)));
  assert.equal(at.refused, 'non-finite-time');
  assert.equal(at.tick, 0n);
  assert.deepEqual(at.sectionIds, []);
  assert.equal(at.prevCue, null);
  assert.equal(at.nextCue, null);
  assert.equal(at.orderRow, null);
});

test("'TPDG': the stage, the severity, the code ordinal, the span, the message", async () => {
  // A document whose anchor this instance cannot read: one error from
  // the DOCUMENT stage, naming the file, with a span into the text.
  const text = readFileSync(fromRepo('corpus/tempo-three-conductors-smf/doc.sjon'), 'utf8');
  const t = await Tempura.load(wasmBytes, text);
  const diags = decodeDiagnostics(zone(t, 'tpr_diagPtr', t.exports.tpr_diagLen()));
  assert.ok(diags.length > 0);
  const d = diags[0];
  assert.equal(d.stage, 'document');
  assert.equal(d.severity, 'error');
  assert.equal(typeof d.code, 'number');
  assert.ok(d.end > d.start, 'the span is a real range');
  assert.ok(d.end <= text.length, 'the span is into the document text');
  assert.match(text.slice(d.start, d.end), /song/, 'and it points at the anchor');
  assert.match(d.message, /song\.mid/);
});

test("'TPDG': an empty zone decodes to no diagnostics", () => {
  assert.deepEqual(decodeDiagnostics(new Uint8Array(0)), []);
});

test("'TPOR': the companion names every placed write and every origin", async () => {
  // The Tide proposal through the real wasm: the two placed lanes' writes
  // carry placement 0, bindings 0 and 1, the phrase children and every
  // repetition; the three origins name their landmark's declaration.
  const TPQ = 46126080n;
  const text = readFileSync(fromRepo('docs/plans/tide/proposed.sjon'), 'utf8');
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));

  // The map comes first: both share the zone, and the entry index a
  // write carries addresses THIS map.
  const map = t.exportScoreMap();
  assert.ok(map, JSON.stringify(t.diagnostics));
  const origins = t.exportScoreOrigins();
  assert.ok(origins, JSON.stringify(t.diagnostics));
  assert.ok(origins.writes.length > 0);
  // The exported decoder is the same reader the method uses.
  const raw = zone(t, 'tpr_mapPtr', t.exports.tpr_exportScoreOrigins(0));
  assert.equal(decodeOrigins(raw).origins.length, origins.origins.length);
  for (const w of origins.writes) {
    assert.ok(w.entry >= 0 && w.entry < map.entries.length, `entry ${w.entry}`);
  }

  // The launch events: one event, child 0, repeats 0..2, bind 0.
  const eventRepeats = new Set();
  // The recall keys: children 0..2 across repeats 0..2, bind 1.
  const keyPairs = new Set();
  for (const w of origins.writes) {
    for (const c of w.contributions) {
      if (c.role === 'event' && c.origin?.binding === 0) {
        assert.equal(c.origin.placement, 0);
        assert.equal(c.origin.child, 0);
        eventRepeats.add(c.origin.repeat);
      }
      if (c.role === 'keyframe' && c.origin?.binding === 1) {
        assert.equal(c.origin.placement, 0);
        keyPairs.add(`${c.origin.child}:${c.origin.repeat}`);
      }
    }
  }
  assert.deepEqual([...eventRepeats].sort(), [0, 1, 2]);
  assert.equal(keyPairs.size, 9);

  // A `(place …)`'s own contribution names the PLACEMENT. It carries no
  // binding either — as a legacy clip's content carries none — so only the
  // role tells the two apart, and a `clip` key on it would send a host
  // looking for a clip that is not there.
  const contributions = origins.writes.flatMap((w) => w.contributions);
  const placementForms = contributions.filter((c) => c.role === 'placement');
  assert.ok(placementForms.length > 0);
  for (const c of placementForms) assert.deepEqual(c.origin, { placement: 0 });
  for (const c of contributions.filter((c) => c.role === 'binding')) {
    assert.deepEqual(Object.keys(c.origin).sort(), ['binding', 'placement']);
  }
  assert.equal(
    contributions.some((c) => c.origin?.clip !== undefined),
    false,
    'this document places by (place …) alone: nothing is a clip’s',
  );

  const slice = (span) => text.slice(span[0], span[1]);
  assert.equal(origins.origins.length, 3);
  assert.deepEqual(
    origins.origins.map((o) => slice(o.from.target)),
    ['call', 'accent', 'close'],
  );
  assert.deepEqual(
    origins.origins.map((o) => o.from.tick),
    [8n * TPQ, 24n * TPQ, 16n * TPQ],
  );
  assert.ok(slice(origins.origins[0].from.declaration).startsWith('(cue :id call'));
  assert.ok(slice(origins.origins[1].from.declaration).startsWith('(cue :id accent'));
  assert.ok(slice(origins.origins[2].from.declaration).startsWith('(section :name close'));
  for (const o of origins.origins) {
    assert.equal(o.kind, 'since');
    assert.equal(o.until, null);
    // One landmark and no window, so there is no outside rule to state.
    assert.equal(o.outside, null, 'a since has no outside rule');
  }
  // The magic the decoder frames on is a four-character code.
  assert.equal(
    String.fromCharCode(
      ORIGINS_MAGIC & 0xff,
      (ORIGINS_MAGIC >> 8) & 0xff,
      (ORIGINS_MAGIC >> 16) & 0xff,
      ORIGINS_MAGIC >>> 24,
    ),
    'TPOR',
  );

  // The timeline's 'TREL' names the appended owners: the placement and
  // each origin `from`, and a `progress` adds the `until` end.
  const owners = decodeTimeline(zone(t, 'tpr_timelinePtr', t.exports.tpr_timeline())).relations.map(
    (r) => r.owner,
  );
  assert.ok(owners.includes('placement'));
  assert.equal(owners.filter((o) => o === 'origin_from').length, 3);

  const progress = await Tempura.load(
    wasmBytes,
    '(timeline :length 8b)\n(tempo-point :at 0q :qpm 120)\n' +
      '(meter-point :at 0b :sig [4 4])\n(section :name close :at 4b :dur 4b)\n' +
      '(lane :name push :kind formula :target pushAmt ' +
      ' :expr (progress (start close) (end close) :outside clamp))\n',
  );
  assert.equal(progress.ok, true, JSON.stringify(progress.diagnostics));
  const pushOwners = decodeTimeline(
    zone(progress, 'tpr_timelinePtr', progress.exports.tpr_timeline()),
  ).relations.map((r) => r.owner);
  assert.ok(pushOwners.includes('origin_until'));

  // A `progress` origin has a window, so it does carry its outside rule.
  const push = progress.exportScoreOrigins();
  assert.ok(push, JSON.stringify(progress.diagnostics));
  assert.equal(push.origins.length, 1);
  assert.equal(push.origins[0].kind, 'progress');
  assert.equal(push.origins[0].outside, 'clamp');
  assert.deepEqual([push.origins[0].from.tick, push.origins[0].until.tick], [4n * TPQ, 8n * TPQ]);
});
