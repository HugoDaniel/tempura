// Events and placements through the real hosts: `tempura.wasm` exports the
// design input, and the pinned `pacer.wasm` — the actual driver — evaluates
// the score it printed.
//
// The assertions are the brief's, folded the way a host reads them: the
// driver returns EVERY write of a tick, and a target's value is its LAST
// writer (the trigger's write comes second and wins; before the first
// onset only the idle track writes).
//
//     idle track + trigger, one target: the packet's fourth component
//     before the first launch is the idle's -1, at each onset 0, and after
//     the last it ages. A scalar `:output age` trigger writes that same
//     number as one lane, bit for bit.
//
// The driver is checked against `pacer-pin.json` first: a proof against a
// different wasm says nothing about the one tempura ships.

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { Pacer } from 'pacer';
import { Tempura } from '../src/index.js';

const fromRepo = (rel) => fileURLToPath(new URL(`../../../${rel}`, import.meta.url));
const require = createRequire(import.meta.url);

const pacerWasmPath = require.resolve('pacer/pacer.wasm');
const pacerBytes = readFileSync(pacerWasmPath);
const pin = JSON.parse(readFileSync(new URL('../pacer-pin.json', import.meta.url), 'utf8'));
const driverSha256 = createHash('sha256').update(pacerBytes).digest('hex');
assert.equal(
  driverSha256,
  pin.wasmSha256,
  `pacer.wasm is ${driverSha256}, and pacer-pin.json pins ${pin.name}@${pin.version} at ` +
    `${pin.wasmSha256} — the folded values below would be a driver nobody pinned`,
);
const pacerModule = new WebAssembly.Module(pacerBytes);
const tempuraModule = new WebAssembly.Module(readFileSync(fromRepo('npm/tempura/tempura.wasm')));

const BEAT = 180_180;
const at = (beat) => Math.round(beat * BEAT);

// The Tide targets, with the arity pacer has to be told: every scalar is
// one lane and jumpPacket is the four-lane packet.
const SCALARS = [
  'stageLook',
  'callAge',
  'hitAge',
  'seaBeat',
  'zoom',
  'pullback',
  'formation',
  'calm',
  'recall',
];
const TIDE_REGISTRIES = [
  [...SCALARS.map((name) => ({ name, ncomp: 1 })), { name: 'jumpPacket', ncomp: 4 }],
];
const AGE_REGISTRIES = [[...TIDE_REGISTRIES[0], { name: 'jumpAge', ncomp: 1 }]];

/** The score `tempura.wasm` prints for a document. */
async function scoreOf(file) {
  const t = await Tempura.instantiate(tempuraModule);
  t.reload(readFileSync(file, 'utf8'));
  const score = t.exportScore();
  assert.ok(score !== null, `tempura.wasm refuses to export: ${JSON.stringify(t.diagnostics)}`);
  return score;
}

/** Every write of one tick, folded by name with last-writer-wins. */
function foldAt(driver, tick) {
  const writes = driver.evalTicks(tick);
  assert.ok(Array.isArray(writes), `the driver answers nothing at tick ${tick}`);
  /** @type {Record<string, number | number[]>} */
  const folded = {};
  for (const write of writes) {
    folded[write.name] =
      write.ncomp === 1 ? write.value[0] : Array.from(write.value.slice(0, write.ncomp));
  }
  return folded;
}

/** A distance in beats, spelled the way a test's message reads. */
const beatOf = (tick) => `${tick / BEAT}b`;

test('events: the Tide proposal exports through the wasm and loads clean in pacer', async () => {
  const score = await scoreOf(fromRepo('docs/plans/tide/proposed.sjon'));
  assert.doesNotMatch(score, /:output/);
  const driver = await Pacer.load(pacerModule, score, { registries: TIDE_REGISTRIES });
  assert.deepEqual(driver.diagnostics, []);
  assert.ok(driver.ok);
});

test('events: before the first onset the idle track wins', async () => {
  const score = await scoreOf(fromRepo('docs/plans/tide/proposed.sjon'));
  const driver = await Pacer.load(pacerModule, score, { registries: TIDE_REGISTRIES });
  for (const tick of [at(0), at(8), at(23) - 1]) {
    assert.deepEqual(foldAt(driver, tick).jumpPacket, [0, -1, 0, -1], `idle at ${beatOf(tick)}`);
  }
});

test('events: the pickup fires one beat before the chorus scene opens', async () => {
  const score = await scoreOf(fromRepo('docs/plans/tide/proposed.sjon'));
  const driver = await Pacer.load(pacerModule, score, { registries: TIDE_REGISTRIES });
  const packet = foldAt(driver, at(23)).jumpPacket;
  assert.equal(packet[0], 0, 'phase at the first onset');
  assert.equal(packet[2], 1, 'gate at 23b: the trigger has fired');
});

test('events: the packet holds its phase while the age keeps counting', async () => {
  const score = await scoreOf(fromRepo('docs/plans/tide/proposed.sjon'));
  const driver = await Pacer.load(pacerModule, score, { registries: TIDE_REGISTRIES });
  assert.deepEqual(foldAt(driver, at(39)).jumpPacket, [1, 2, 1, 0], 'the final onset');
  assert.deepEqual(foldAt(driver, at(40)).jumpPacket, [1, 2, 0, 1], 'one beat after it');
  assert.deepEqual(foldAt(driver, at(52)).jumpPacket, [1, 2, 0, 13], 'the end');
  assert.deepEqual(foldAt(driver, at(56)).jumpPacket, [1, 2, 0, 13], 'one bar past the end');
  assert.deepEqual(foldAt(driver, at(92)).jumpPacket, [1, 2, 0, 13], 'ten bars past the end');
});

test('events: jumpAge is jumpPacket[3] bit for bit, at every probe', async () => {
  const score = await scoreOf(fromRepo('src/cli/testdata/place-age.sjon'));
  assert.match(score, /\(trigger :target jumpAge :at \[[^\]]*\] :output age\)/);
  const driver = await Pacer.load(pacerModule, score, { registries: AGE_REGISTRIES });

  const bits = (x) => new Uint32Array(new Float32Array([x]).buffer)[0];
  const ticks = [
    at(0),
    at(8),
    at(23) - 1,
    at(23),
    at(23) + 1,
    at(31) - 1,
    at(31),
    at(31) + 1,
    at(39) - 1,
    at(39),
    at(39) + 1,
    at(40),
    at(48),
    at(52),
    at(56),
    at(92),
  ];
  const onsets = new Set([at(23), at(31), at(39)]);
  for (const tick of ticks) {
    const folded = foldAt(driver, tick);
    const packet = folded.jumpPacket;
    const age = folded.jumpAge;
    assert.equal(typeof age, 'number', `jumpAge wrote at ${beatOf(tick)}`);
    assert.equal(bits(age), bits(packet[3]), `jumpAge is the packet's fourth at ${beatOf(tick)}`);
    if (tick < at(23)) assert.equal(age, -1, `idle before the first onset at ${beatOf(tick)}`);
    if (onsets.has(tick)) assert.equal(age, 0, `an onset zeroes the age at ${beatOf(tick)}`);
    if (tick >= at(52)) assert.equal(age, 13, `the age holds at ${beatOf(tick)}`);
  }
});

test('events: the same ticks in any order fold to the same values', async () => {
  const score = await scoreOf(fromRepo('src/cli/testdata/place-age.sjon'));
  const driver = await Pacer.load(pacerModule, score, { registries: AGE_REGISTRIES });
  const ticks = [at(0), at(23) - 1, at(23), at(31), at(40), at(52), at(92)];
  const ascending = ticks.map((tick) => foldAt(driver, tick));
  const descending = [...ticks]
    .reverse()
    .map((tick) => foldAt(driver, tick))
    .reverse();
  const order = [3, 0, 6, 2, 5, 1, 4];
  const shuffled = order.map((i) => foldAt(driver, ticks[i]));
  assert.deepEqual(descending, ascending);
  assert.deepEqual(
    shuffled,
    order.map((i) => ascending[i]),
  );
});

test('events: the packet-only export spells no :output anywhere', async () => {
  const score = await scoreOf(fromRepo('docs/plans/tide/proposed.sjon'));
  assert.equal(score.includes(':output'), false);
  assert.match(
    score,
    /\(track :target jumpPacket\n {2}\(key :at 0bar :value \[0 -1 0 -1\] :ease hold\)\)/,
  );
  assert.match(score, /\(trigger :target jumpPacket :at \[23b 31b 39b\]\)/);
});
