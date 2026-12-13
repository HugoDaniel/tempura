// The Tide cut, through the package: one `retime` on the chorus section,
// and every position written against it follows with no text of its own
// changed. The same edit is pinned natively in `src/edit/ops_native.zig`
// and step by step in `corpus/edit-retime-landmark/`; what is under test
// here is that `./ops` reaches the same engine with the same answer over
// the wasm, and that the document it hands back exports to the alternate
// twin's score — the plan's own acceptance.

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Tempura } from '../src/index.js';
import * as ops from '../src/ops.js';

const fromRoot = (rel) => fileURLToPath(new URL(`../${rel}`, import.meta.url));
const fromRepo = (rel) => fileURLToPath(new URL(`../../../${rel}`, import.meta.url));

const wasmBytes = readFileSync(fromRoot('tempura.wasm'));
const proposed = readFileSync(fromRepo('docs/plans/tide/proposed.sjon'), 'utf8');

// One beat of 4/4, in the ticks every position here is a number of — a
// plain number: the piece is 52 beats long, far inside a safe integer.
const BEAT = 46126080;
const beat = (n) => n * BEAT;

/**
 * `Diag.Code`'s variants in ordinal order, read from the enum itself: the
 * ordinal is the wire, and the enum is append-only, so a test that wants to
 * name a code reads it here rather than hard-coding a number. Repo-root
 * reads are test-only.
 */
const DIAG_CODES = (() => {
  const src = readFileSync(fromRepo('src/Diag.zig'), 'utf8');
  const body = src.slice(src.indexOf('pub const Code = enum(u16) {'));
  return [...body.slice(0, body.indexOf('\n};')).matchAll(/^ {4}([a-z][a-z0-9_]*),$/gm)].map(
    (m) => m[1],
  );
})();
const diagCode = (name) => {
  const at = DIAG_CODES.indexOf(name);
  assert.ok(at >= 0, `src/Diag.zig has no code named ${name}`);
  return at;
};

const CHORUS = '(section :name chorus :at 24b :until 52b)';

/** The proposal with one line re-spelled, and nothing else. */
const withLine = (from, to) => {
  assert.equal(proposed.split(from).length, 2, `${from} is in the proposal once`);
  return proposed.replace(from, to);
};

/**
 * A score from its `(transport ` on, the cue comments left out: the two
 * things that differ between the proposal's export and its absolute twin
 * (the header names the source file; the proposal carries two cues).
 */
const fromTransport = (text) =>
  text
    .slice(text.indexOf('(transport '))
    .split('\n')
    .filter((line) => !line.startsWith('; cue '))
    .join('\n')
    .trim();

/** The chorus section, and nothing else: one tick inside it. */
const chorus = () => ops.sel({ kinds: ['section'], range: [beat(24), beat(24) + 1] });

const placements = () => ops.sel({ kinds: ['place'] });

/** The proposal, loaded clean. */
async function loaded() {
  const t = await Tempura.load(wasmBytes, proposed);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  return t;
}

test('the Tide cut: one retime on the chorus, and nothing else moves', async () => {
  const t = await loaded();
  const planned = t.plan(ops.retime({ sel: chorus(), to: beat(26) }));
  assert.deepEqual(planned.diagnostics, []);
  // One action, the section's `:at` — a tick, which the printer spells in
  // quarters. `:until 52b` is a fixed endpoint and is not written.
  assert.equal(
    planned.actions,
    '[\n{"op":"set_keyword","root":8,"path":[],"key":"at","value":{"$num":[26,"q"]}}\n]\n',
  );

  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(t.text, withLine(CHORUS, '(section :name chorus :at 26q :until 52b)'));
  // What the plan says stays: the drum, the conductor and the end.
  assert.match(t.text, /:name "Drum accent" :at 24b/);
  assert.match(t.text, /\(tempo-point :at 16q :qpm 166\)/);
  assert.match(t.text, /:length 52b/);
});

test('the cut document exports to the score of its alternate twin', async () => {
  const t = await loaded();
  const applied = t.apply(ops.retime({ sel: chorus(), to: beat(26) }));
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));

  const score = t.exportScore();
  assert.notEqual(score, null, JSON.stringify(t.diagnostics));
  const alternate = readFileSync(fromRepo('docs/plans/tide/expected/alternate.score.sjon'), 'utf8');
  assert.equal(fromTransport(score), fromTransport(alternate));
});

test('a form written against a landmark moves by its offset, and stays one', async () => {
  const t = await loaded();
  // The `shot` curve's second keyframe is `(start chorus)` — on the cut.
  // A beat later is the same landmark, one beat after it; never `25b`.
  const shot = ops.sel({ lanes: ['shot'], kinds: ['keyframe'], range: [beat(24), beat(25)] });
  const applied = t.apply(ops.retime({ sel: shot, to: beat(25) }));
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(
    t.text,
    withLine(
      '(keyframe :at (start chorus) :value 1 :ease hold)',
      '(keyframe :at (start chorus 1b) :value 1 :ease hold)',
    ),
  );

  // And the section's move carries it along with no text of its own: the
  // cut on the edited document puts the keyframe at 27b, still one beat
  // after the chorus.
  const cutToo = t.apply(ops.retime({ sel: chorus(), to: beat(26) }));
  assert.equal(cutToo.ok, true, JSON.stringify(cutToo.diagnostics));
  assert.match(t.text, /\(section :name chorus :at 26q :until 52b\)/);
  assert.match(t.text, /\(keyframe :at \(start chorus 1b\) :value 1 :ease hold\)/);
});

test('a retime that would close a section before it opens is refused', async () => {
  const t = await loaded();
  // Chorus back to 12b: `close` opens at 16b and ends where the chorus
  // starts, so it would close four beats before it opens.
  const planned = t.plan(ops.retime({ sel: chorus(), to: beat(12) }));
  assert.equal(planned.actions, '[]\n');
  const [diag] = planned.diagnostics;
  assert.equal(diag.stage, 'operation');
  assert.equal(diag.severity, 'error');
  assert.equal(diag.code, diagCode('bounds_reversed'));
  // Said at the closing that would be reversed: `close`'s `:until`.
  assert.equal(proposed.slice(diag.start, diag.end), '(start chorus)');
  assert.equal(t.text, proposed, 'the document stands');
});

test('a placement is a target: resize, retime and remove', async () => {
  const t = await loaded();
  const placed = t.apply(ops.resize({ sel: placements(), repeat: 2 }));
  assert.equal(placed.ok, true, JSON.stringify(placed.diagnostics));
  assert.match(t.text, /\(place :phrase jump :at \(start chorus -1b\) :repeat 2\n/);

  // It has no `:dur` of its own: a length asked of placements alone is an
  // empty range, said over the placement.
  const sized = t.apply(ops.resize({ sel: placements(), dur: BEAT }));
  assert.equal(sized.ok, false);
  assert.deepEqual(
    sized.diagnostics.map((d) => [d.stage, d.severity, d.code]),
    [['operation', 'error', diagCode('edit_range_empty')]],
  );
  // Said over the placement, the one target the ask does not fit.
  const [empty] = sized.diagnostics;
  assert.ok(t.text.slice(empty.start, empty.end).startsWith('(place '));

  // Its `:at` is a relation, so it moves by its offset like any other.
  const moved = t.apply(ops.retime({ sel: placements(), to: beat(24) }));
  assert.equal(moved.ok, true, JSON.stringify(moved.diagnostics));
  assert.match(t.text, /\(place :phrase jump :at \(start chorus 0b\) :repeat 2\n/);

  const removed = t.apply(ops.remove({ sel: placements() }));
  assert.equal(removed.ok, true, JSON.stringify(removed.diagnostics));
  assert.equal(t.text.includes('(place '), false);
  assert.equal(t.text.includes('(bind '), false, 'the bindings go with it');
  // The phrase it placed is a definition, and stays.
  assert.match(t.text, /\(phrase :name jump :length 8b/);
});
