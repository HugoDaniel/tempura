// Origins, folded by the REAL pacer.wasm.
//
// The Zig suite asserts the lowering's TEXT: `(since …)` becomes
// `(- beat N)` and a `progress` a normalized window. This file asserts
// what that text MEANS: tempura.wasm exports a document whose formula
// lanes name landmarks, pacer.wasm loads the score, and every value the
// driver folds at a tick is the relation's arithmetic — before, at,
// inside and after each window.
//
// The Tide conductor is deliberate: 120 QPM to 16b and 166 after, `[4 4]`
// throughout. Pacer's beat is the musical beat there, which is the one
// condition the lowering needs. One origin sits a single PACER tick past
// 16b, where the shortest exact decimal is not the same as the printed
// beat and `(- beat N)` must still be exactly 0.

import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Pacer } from 'pacer';
import { Tempura } from '../src/index.js';

const fromRepo = (rel) => fileURLToPath(new URL(`../../../${rel}`, import.meta.url));
const require = createRequire(import.meta.url);

const tempuraModule = new WebAssembly.Module(readFileSync(fromRepo('npm/tempura/tempura.wasm')));
const pacerModule = new WebAssembly.Module(readFileSync(require.resolve('pacer/pacer.wasm')));

const DOC = `(timeline :title "Origins" :length 56b :end hold)
(tempo-point :at 0q :qpm 120)
(tempo-point :at 16q :qpm 166)
(meter-point :at 0q :sig [4 4])
(cue :id call :name "First call" :at 8b)
(cue :id accent :name "Drum accent" :at 24b)
(section :name close :at 16b :dur 8b)
(section :name chorus :at 24b :until 52b)
(lane :name call-time :kind formula :target callAge :expr (since (at-cue call)))
(lane :name hit-time :kind formula :target hitAge :expr (since (at-cue accent)))
(lane :name sea-time :kind formula :target seaBeat :expr (+ 17 (since (start close))))
(lane :name push :kind formula :target pushAmt
  :expr (progress (start close) (end close) :outside clamp))
(lane :name water :kind formula :target waterAmt
  :expr (progress (start close) (end close) :outside extend))
(lane :name odd :kind formula :target oddAge :expr (since (start close 256t)))
`;

/** One visual bus; every target is a scalar this document writes. */
const REGISTRIES = [
  [
    { name: 'callAge' },
    { name: 'hitAge' },
    { name: 'seaBeat' },
    { name: 'pushAmt' },
    { name: 'waterAmt' },
    { name: 'oddAge' },
  ],
];

/** A beat on `[4 4]`'s pacer grid: one bar is 720720 ticks, four beats. */
const BEAT = 180180n;
const tickAt = (beat) => BigInt(beat) * BEAT;

/** The scalar `name` writes at `tick`, or undefined when it wrote none. */
function valueAt(driver, tick, name) {
  const writes = driver.evalTicks(tick);
  assert.ok(writes !== null, `nothing evaluated at tick ${tick}`);
  for (const write of writes) {
    if (write.name === name) return write.value[0];
  }
  return undefined;
}

test('origins: tempura exports, pacer folds every origin as the landmark says', async () => {
  const tempura = await Tempura.instantiate(tempuraModule);
  const loaded = tempura.reload(DOC);
  assert.equal(loaded.ok, true, JSON.stringify(loaded.diagnostics));

  const score = tempura.exportScore();
  assert.ok(score, `a score came back: ${JSON.stringify(tempura.diagnostics)}`);

  // The lowering, as the wasm printed it, is baseline's text.
  assert.match(score, /\(track :target callAge :expr \(- beat 8\)\)/);
  assert.match(score, /\(track :target hitAge :expr \(- beat 24\)\)/);
  assert.match(score, /\(track :target seaBeat :expr \(\+ 17 \(- beat 16\)\)\)/);
  assert.match(score, /\(track :target pushAmt :expr \(clamp \(\/ \(- beat 16\) 8\) 0 1\)\)/);
  assert.match(score, /\(track :target waterAmt :expr \(\/ \(- beat 16\) 8\)\)/);

  const driver = await Pacer.load(pacerModule, score, { registries: REGISTRIES });
  assert.equal(driver.ok, true, JSON.stringify(driver.diagnostics));

  // `since`: signed beats since the landmark, negative before it. The
  // brief's own numbers: hitAge 0 at 24b and 2 at 26b.
  assert.equal(valueAt(driver, tickAt(23), 'hitAge'), -1);
  assert.equal(valueAt(driver, tickAt(24), 'hitAge'), 0);
  assert.equal(valueAt(driver, tickAt(26), 'hitAge'), 2);
  assert.equal(valueAt(driver, tickAt(30), 'hitAge'), 6);
  assert.equal(valueAt(driver, tickAt(6), 'callAge'), -2);
  assert.equal(valueAt(driver, tickAt(8), 'callAge'), 0);
  assert.equal(valueAt(driver, tickAt(12), 'callAge'), 4);

  // A compound expression keeps its structure: 17 beats of phase plus
  // the beats since the close shot opens — 25 at the cut, 27 two on.
  assert.equal(valueAt(driver, tickAt(12), 'seaBeat'), 13);
  assert.equal(valueAt(driver, tickAt(16), 'seaBeat'), 17);
  assert.equal(valueAt(driver, tickAt(24), 'seaBeat'), 25);
  assert.equal(valueAt(driver, tickAt(26), 'seaBeat'), 27);

  // `progress` is 0 at the first end and 1 at the second; clamp holds the
  // ends, extend runs on with the same line.
  assert.equal(valueAt(driver, tickAt(12), 'pushAmt'), 0);
  assert.equal(valueAt(driver, tickAt(16), 'pushAmt'), 0);
  assert.equal(valueAt(driver, tickAt(20), 'pushAmt'), 0.5);
  assert.equal(valueAt(driver, tickAt(24), 'pushAmt'), 1);
  assert.equal(valueAt(driver, tickAt(30), 'pushAmt'), 1);

  assert.equal(valueAt(driver, tickAt(12), 'waterAmt'), -0.5);
  assert.equal(valueAt(driver, tickAt(16), 'waterAmt'), 0);
  assert.equal(valueAt(driver, tickAt(20), 'waterAmt'), 0.5);
  assert.equal(valueAt(driver, tickAt(24), 'waterAmt'), 1);
  assert.equal(valueAt(driver, tickAt(28), 'waterAmt'), 1.5);

  // The off-beat origin is exactly 0 where it landed: one pacer tick past
  // 16b, a tick no whole decimal of a beat names. One tick on, the value
  // is a 180180th of a beat — f32 carries it approximately.
  assert.equal(valueAt(driver, tickAt(16) + 1n, 'oddAge'), 0);
  const next = valueAt(driver, tickAt(16) + 2n, 'oddAge');
  assert.ok(Math.abs(next - 1 / 180180) < 1e-7, `one tick on: ${next}`);
});
