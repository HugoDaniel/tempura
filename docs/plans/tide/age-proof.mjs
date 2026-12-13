// The scalar trigger age, proved.
//
// Tide's launch lane drives the packet, and the same age as one scalar:
//
//   (bind :lane launch :target jumpPacket :output packet :idle [0 -1 0 -1])
//   (bind :lane launch :target jumpAge    :output age    :idle -1)
//
// tempura lowers the second to a global scalar idle track followed by pacer's
// native `:output age` trigger (pacer 0.3.0). Through tempura.wasm and the
// PINNED pacer.wasm, over one document that carries both binds, this proves:
//
//   1. `jumpAge` is `jumpPacket`'s fourth component BIT FOR BIT, at every
//      probe — two spellings of one number.
//   2. `jumpAge` is the oracle's age, the rule written independently in
//      score-oracle.mjs: the beat minus the latest launch, -1 before the
//      first. Exact on a whole beat, the fixture's tolerance elsewhere.
//   3. Before the first onset it is -1, at every onset 0, and after the final
//      onset it keeps counting — to exactly `52 - last launch` at 52b under
//      `:end hold`, where it stays.
//   4. None of it depends on how the driver was seeked: ascending,
//      descending (backward seeks), shuffled, and a DIRECT seek — a fresh
//      driver whose first evaluation is the probe itself.
//
// Run from the Tempura root:
//
//   node docs/plans/tide/age-proof.mjs [DOCUMENT] [EDIT]
//
// DOCUMENT defaults to the proposal with the `jumpAge` bind and EDIT to the
// oracle's name for it, `baseline`. TEMPURA points at another CLI, as in
// check.mjs. accept.mjs imports `proveAge` for every edit's own document.

import assert from 'node:assert/strict';
import { readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { bits, foldAt, loadKit, path, repo, sameBits, wasmScore } from './kit.mjs';
import { EDITS, expectAt, launches } from './score-oracle.mjs';
import { readScore } from './score-text.mjs';

// One musical beat in pacer's ticks: the meter is 4/4 throughout the score,
// and `readScore` checks that the export's is this one.
const PACER_BEAT = 180_180;

// The Tide targets, with the arity pacer has to be told: every scalar is one
// lane, jumpPacket is the four-lane packet, and jumpAge is the scalar age.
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
  'jumpAge',
];
/** The registries an age-enabled score loads under. */
export const AGE_REGISTRIES = [[...SCALARS.map((name) => ({ name, ncomp: 1 })), { name: 'jumpPacket', ncomp: 4 }]];

const pacerTick = (beat) => Math.round(beat * PACER_BEAT);
const hex = (x) => bits(x).toString(16).padStart(8, '0');

/**
 * Where to ask about the age: every exact probe of the fixture that names
 * the edit, one tick before, on and after each onset and each of the cut's
 * edges, the whole climb after the final onset, and the end where the
 * transport holds.
 *
 * `rule`, when set, is the sentence of the plan the probe stands for and
 * `expect` the exact value it must show.
 *
 * @param {string} oracle
 * @param {typeof import('./score-points.json')} fixture
 */
export function ageProbes(oracle, fixture) {
  const { cut } = EDITS[oracle];
  const due = launches(oracle);
  const first = due[0];
  const last = due[due.length - 1];
  const end = 52;
  /** @type {{ tick: number, label: string, beat: number, exact: boolean, rule?: string, expect?: number }[]} */
  const list = [];
  const probe = (tick, label, rule, expect) => {
    const past = tick > pacerTick(end);
    // Under :end hold the driver answers a tick past :dur with the frame at
    // :dur itself, so the oracle is asked about the end there.
    const beat = past ? end : tick / PACER_BEAT;
    list.push({
      tick,
      label: past ? `${label}, past :dur where the transport holds` : label,
      beat,
      // A whole beat is compared exactly; a tick either side of one is not
      // that beat, and gets the fixture's tolerance.
      exact: Number.isInteger(beat),
      rule,
      expect,
    });
  };

  // check.mjs's discipline: a beat is rounded back onto the tick it names.
  for (const { edit, beat } of fixture.exactTicks) {
    if (edit !== oracle || beat > end) continue;
    probe(pacerTick(beat), `exact probe ${beat}b`);
  }
  // Well before the first launch, where the idle writer stands alone.
  for (const beat of [0, 4, 8, 12, 20]) {
    if (beat <= first - 3) probe(pacerTick(beat), `${beat}b, before the first onset`, 'idle', -1);
  }
  // Before, at and after each onset: the age is 0 on the tick and nowhere
  // else.
  for (const beat of due) {
    probe(pacerTick(beat) - 1, `the tick before the onset ${beat}b`);
    probe(pacerTick(beat), `the onset ${beat}b`, 'onset', 0);
    probe(pacerTick(beat) + 1, `the tick after the onset ${beat}b`);
  }
  // The cut's other edges and the tempo break, a tick either side.
  for (const beat of [8, 16, 24, cut, cut + 4, cut + 6.5, cut + 14.5, 48, 51]) {
    for (const [step, when] of [[-1, 'before'], [1, 'after']]) {
      const tick = pacerTick(beat) + step;
      if (tick >= 0 && tick < pacerTick(end)) probe(tick, `the tick ${when} ${beat}b`);
    }
  }
  // After the final onset the age keeps counting, one beat at a time, to the
  // end of the piece.
  for (let beat = last + 1; beat <= end; beat += 1) {
    probe(pacerTick(beat), `${beat}b, aging after the final onset`, 'aging', beat - last);
  }
  // …and at the end it is exactly this, and stays there.
  const held = end - last;
  for (const tick of [pacerTick(end), pacerTick(end) + 1, pacerTick(53), pacerTick(56), pacerTick(60), pacerTick(64), pacerTick(76), pacerTick(92)]) {
    probe(tick, `${tick / PACER_BEAT}b, at or past the end`, 'held', held);
  }
  const seen = new Set();
  return list
    .filter((p) => !seen.has(p.tick) && seen.add(p.tick))
    .sort((x, y) => x.tick - y.tick);
}

/** A deterministic permutation of `0..n - 1`: Fisher–Yates over a small
 * linear generator, so a run is repeatable without a seed argument. */
function shuffledOrder(n) {
  const order = Array.from({ length: n }, (_, i) => i);
  let state = 0x9e3779b9 ^ n;
  const next = () => (state = (Math.imul(state, 1664525) + 1013904223) >>> 0);
  for (let i = n - 1; i > 0; i -= 1) {
    const j = next() % (i + 1);
    [order[i], order[j]] = [order[j], order[i]];
  }
  return order;
}

/** Why two probe lists leave each other, as lines. */
function seekDifferences(mine, theirs, probes, how) {
  const found = [];
  probes.forEach((probe, i) => {
    const a = mine[i];
    const b = theirs[i];
    if (a === null || b === null) {
      if (a !== b) found.push(`${probe.label}: one driver answers and the other does not`);
      return;
    }
    if (!sameBits(a, b)) {
      found.push(`${probe.label}: ${how} fold jumpAge to ${a.jumpAge} (${hex(a.jumpAge)}) and an ascending seek to ${b.jumpAge} (${hex(b.jumpAge)})`);
    }
  });
  return found;
}

/**
 * The proof over one age-enabled score.
 *
 * @param {Awaited<ReturnType<typeof loadKit>>} kit
 * @param {string} score - the text tempura.wasm printed
 * @param {string} oracle - the edit's name in score-oracle.mjs
 * @param {typeof import('./score-points.json')} fixture
 * @returns {Promise<{ probes: number, orders: number }>}
 */
export async function proveAge(kit, score, oracle, fixture) {
  assert.ok(EDITS[oracle], `${oracle} is not an edit the oracle knows`);
  assert.match(score, /\(trigger :target jumpAge :at \[[^\]]*\] :output age\)/, 'the age trigger');
  assert.match(score, /\(track :target jumpAge\n {2}\(key :at 0bar :value -1 :ease hold\)\)/, 'the scalar idle writer');

  const fresh = async () => {
    const driver = await kit.Pacer.load(kit.wasm, score, { registries: AGE_REGISTRIES });
    assert.deepEqual(driver.diagnostics, [], 'pacer.wasm reports on the export');
    assert.ok(driver.ok, 'pacer.wasm does not arm the export');
    return driver;
  };

  const probes = ageProbes(oracle, fixture);
  const ticks = probes.map((p) => p.tick);
  const ascendingDriver = await fresh();
  const ascending = ticks.map((tick) => foldAt(ascendingDriver, tick));

  /** @type {string[]} */
  const problems = [];
  probes.forEach((probe, i) => {
    const where = `${probe.label}, tick ${probe.tick} (beat ${probe.beat})`;
    const folded = ascending[i];
    if (folded === null) {
      problems.push(`${where}: the driver answers nothing at this tick`);
      return;
    }
    const packet = folded.jumpPacket;
    const age = folded.jumpAge;
    if (!Array.isArray(packet) || packet.length !== 4) {
      problems.push(`${where}: jumpPacket is not a four-lane packet: ${JSON.stringify(packet)}`);
      return;
    }
    if (typeof age !== 'number') {
      problems.push(`${where}: jumpAge wrote nothing`);
      return;
    }
    // 1. The same bits.
    if (bits(age) !== bits(packet[3])) {
      problems.push(`${where}: jumpAge is ${age} (${hex(age)}) and jumpPacket.w is ${packet[3]} (${hex(packet[3])})`);
    }
    // 2. The oracle's rule.
    const want = expectAt(oracle, probe.beat).jumpPacket[3];
    const off = probe.exact ? age !== want : Math.abs(age - want) > fixture.tolerance;
    if (off) problems.push(`${where}: the oracle's age is ${want} and jumpAge is ${age}`);
    // 3. The plan's sentences.
    if (probe.rule === 'idle' && age !== -1) problems.push(`${where}: before the first onset the age must be -1, and is ${age}`);
    if (probe.rule === 'onset' && age !== 0) problems.push(`${where}: at an onset the age must be 0, and is ${age}`);
    if ((probe.rule === 'aging' || probe.rule === 'held') && age !== probe.expect) {
      problems.push(`${where}: the age must be exactly ${probe.expect}, and is ${age}`);
    }
  });

  // 4. However the driver is seeked.
  const descendingDriver = await fresh();
  const descending = [...ticks].reverse().map((tick) => foldAt(descendingDriver, tick)).reverse();
  const order = shuffledOrder(ticks.length);
  const shuffledDriver = await fresh();
  const shuffled = order.map((i) => foldAt(shuffledDriver, ticks[i]));
  const direct = [];
  for (const tick of ticks) direct.push(foldAt(await fresh(), tick));

  problems.push(
    ...seekDifferences(descending, ascending, probes, 'a backward seek'),
    ...seekDifferences(shuffled, order.map((i) => ascending[i]), probes.map((_, i) => probes[order[i]]), 'a shuffled seek'),
    ...seekDifferences(direct, ascending, probes, 'a direct seek'),
  );
  assert.ok(problems.length === 0, `the scalar age leaves its proof:\n  ${problems.slice(0, 12).join('\n  ')}`);
  return { probes: probes.length, orders: 4 };
}

const invoked = (() => {
  if (process.argv[1] === undefined) return false;
  try {
    return realpathSync(process.argv[1]) === fileURLToPath(import.meta.url);
  } catch {
    return false;
  }
})();

if (invoked) {
  const args = process.argv.slice(2);
  if (args.length > 2) {
    console.error('usage: node docs/plans/tide/age-proof.mjs [DOCUMENT] [EDIT]');
    process.exit(2);
  }
  const document = args[0] ?? fileURLToPath(repo('src/cli/testdata/place-age.sjon'));
  const edit = args[1] ?? 'baseline';
  const fixture = JSON.parse(readFileSync(path('score-points.json'), 'utf8'));
  try {
    const kit = await loadKit();
    const score = await wasmScore(kit, readFileSync(document, 'utf8'));
    const { probes, orders } = await proveAge(kit, score, edit, fixture);
    console.log(`PASS scalar age ${edit}: jumpAge is jumpPacket.w bit for bit at ${probes} probes, in ${orders} seek orders`);
  } catch (error) {
    console.error(error instanceof assert.AssertionError ? error.message : (error.stack ?? String(error)));
    process.exitCode = 1;
  }
}
