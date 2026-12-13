// The Tide acceptance: docs/plans/tide/README.md's "Acceptance and
// handoff", run rather than read.
//
// Every case is one timeline document and the absolute Pacer text its
// export must be equivalent to. An active case is held to this, in order:
//
//   1. it exists: a document the edit engine makes is MADE here, by the CLI
//      and by tempura.wasm, which must print one document (edits.mjs)
//   2. it loads: `tempura validate` exits 0
//   3. native and WASM parity: the CLI and tempura.wasm print one score
//      from `(transport ` on
//   4. twin equivalence: by resolved positions, ordered writers and
//      easing (score-text.mjs)
//   5. folded values: pacer.wasm, the real driver, writes what the oracle
//      says at every exact probe and around every edge
//   6. the packet-only regression: no `:output`, so a 0.2.0 runtime still
//      loads the score
//   7. the scalar age: the same document with the `jumpAge` bind proves
//      that `:output age` is the packet's fourth component BIT FOR BIT —
//      before, at and after every onset, and however the driver is seeked
//      (age-proof.mjs)
//   8. the brief's table comes out of the export, and its sentences out of
//      the driver
//   9. undo: a transaction's record restores what the transaction started
//      from, is refused once the document has moved on, and the undone
//      document — rebuilt by a new process and a new instance — is the
//      baseline again, the age included
//
// and the driver that answered 5, 7 and 8 is named by its sha256, next to
// the pin.
//
// Run from the Tempura root:
//
//   node docs/plans/tide/accept.mjs
//
// Every case must be made, load and pass; one that cannot is a FAIL and the
// exit is 1. The edited documents are rebuilt on every run, in a scratch
// directory, from the design input: nothing is cached. TEMPURA points at
// another CLI, as in check.mjs; TIDE_SCRATCH names a directory to leave the
// rebuilt documents in.

import assert from 'node:assert/strict';
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { proveAge } from './age-proof.mjs';
import { AGE_SOURCE, produce, proveUndo, RECIPES } from './edits.mjs';
import { ask, foldAt, loadKit, repo, wasmScore } from './kit.mjs';
import { EDITS, differences, expectAt, launches } from './score-oracle.mjs';
import { BRIEF_ROWS, briefRow, compareScores, readScore, rowCells } from './score-text.mjs';

// The comparison a case's twin step runs, on its own for anyone who wants
// to ask it about two scores directly.
export { compareScores } from './score-text.mjs';

const here = fileURLToPath(new URL('./', import.meta.url));
const path = (name) => fileURLToPath(new URL(name, import.meta.url));
const cli = process.env.TEMPURA || fileURLToPath(repo('zig-out/bin/tempura'));
const pacerPin = JSON.parse(readFileSync(repo('npm/tempura/pacer-pin.json'), 'utf8'));
const points = JSON.parse(readFileSync(path('score-points.json'), 'utf8'));

// schema/pacer.sjon in this repository mirrors the manifest of the release
// the pin names: pacer 0.3.0 since 2026-12-13, whose trigger :output age
// the scalar proofs ride on. (The brief recorded a mirror at 0.2.0 beside a
// 0.1.0 driver; the two moved together.)
const MIRRORED_MANIFEST = 'pacer 0.3.0';

// One musical beat in pacer's ticks: the meter is 4/4 throughout the score.
const PACER_BEAT = 180_180;

/**
 * The cases, in order. Paths are relative to this directory. `twin` is
 * the absolute Pacer text the export must be equivalent to and `oracle`
 * the edit name score-oracle.mjs and score-points.json know it by.
 *
 * A `recipe` case has no file: its document is what the edit engine makes
 * of the design input (edits.mjs), and `undo` says the making is one
 * transaction whose undo is proven. `ageDoc` is a document that differs
 * from the case's only by the scalar age bind, for the age proof.
 */
export const CASES = Object.freeze([
  // The four documents that exist today, against the text tempura 0.1.0
  // exported for them.
  {
    name: 'baseline',
    doc: 'absolute/baseline.sjon',
    twin: 'expected/baseline.score.sjon',
    oracle: 'baseline',
  },
  {
    name: 'alternate',
    doc: 'absolute/alternate.sjon',
    twin: 'expected/alternate.score.sjon',
    oracle: 'alternate',
  },
  {
    name: 'repeat-2',
    doc: 'absolute/repeat-2.sjon',
    twin: 'expected/repeat-2.score.sjon',
    oracle: 'repeat-2',
  },
  {
    name: 'rename-close',
    doc: 'absolute/rename-close.sjon',
    twin: 'expected/rename-close.score.sjon',
    oracle: 'rename-close',
  },

  // The design input, and the three edits the acceptance table makes of it.
  {
    name: 'proposed',
    doc: 'proposed.sjon',
    twin: 'expected/baseline.score.sjon',
    oracle: 'baseline',
    // The same document with `(bind :lane launch :target jumpAge :output
    // age :idle -1)` beside the packet's.
    ageDoc: AGE_SOURCE,
  },
  {
    name: 'proposed-cut-26',
    recipe: 'proposed-cut-26',
    twin: 'expected/alternate.score.sjon',
    oracle: 'alternate',
  },
  {
    name: 'proposed-repeat-2',
    recipe: 'proposed-repeat-2',
    twin: 'expected/repeat-2.score.sjon',
    oracle: 'repeat-2',
  },
  {
    name: 'proposed-rename-close',
    recipe: 'proposed-rename-close',
    undo: true,
    twin: 'expected/rename-close.score.sjon',
    oracle: 'rename-close',
  },
]);

// The brief's two sentences, as exact values at exact beats: "For the moved
// cut, require stageLook=0, hitAge=0, seaBeat=25, jumpPacket.w=-1 at 24b and
// 1, 2, 27, 1 at 26b. With two repeats, require age 9 and recall 1 at 40b."
const SENTENCES = Object.freeze({
  alternate: [
    [24, { stageLook: 0, hitAge: 0, seaBeat: 25, 'jumpPacket[3]': -1 }],
    [26, { stageLook: 1, hitAge: 2, seaBeat: 27, 'jumpPacket[3]': 1 }],
  ],
  'repeat-2': [[40, { 'jumpPacket[3]': 9, recall: 1 }]],
});

// Every target of the Tide score, with the arity pacer has to be told. A
// formula and a curve write a scalar; jumpPacket is a note target's vec4.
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
const REGISTRIES = [
  [...SCALARS.map((name) => ({ name, ncomp: 1 })), { name: 'jumpPacket', ncomp: 4 }],
];

// Beats well before the first launch of any edit, where the idle lane
// stands alone.
const EARLY = [0, 4, 12, 20];

const text = (buffer) => buffer.toString('utf8');
const indent = (block, pad) =>
  block
    .split('\n')
    .map((line) => pad + line)
    .join('\n');
/** The first lines of a report, so one failing case cannot flood the run. */
const listed = (lines) =>
  lines
    .slice(0, 12)
    .map((line) => `  ${line}`)
    .join('\n') + (lines.length > 12 ? `\n  and ${lines.length - 12} more` : '');
const messageOf = (error) =>
  error instanceof assert.AssertionError ? error.message : (error.stack ?? String(error));

const ended = (run) => (run.signal ? `is killed by ${run.signal}` : `exits ${run.status}`);

/** Where the CLI's score and the wasm's stop agreeing, or null when they
 * agree. Both are read from the line `(transport ` opens, because before
 * it the header names the source, which the wasm has no name for. */
function parityClash(native, wasm) {
  const body = (score) => {
    const newline = score.indexOf('\n(transport ');
    return newline < 0 ? null : score.subarray(newline + 1);
  };
  const mine = body(native);
  const theirs = body(wasm);
  if (mine === null || theirs === null) {
    return mine === theirs ? null : 'one of the two scores has no (transport ...) form of its own';
  }
  if (mine.equals(theirs)) return null;
  const left = text(mine).split('\n');
  const right = text(theirs).split('\n');
  const at = left.findIndex((line, index) => line !== right[index]);
  return `line ${at + 1} of the score: the CLI prints "${left[at]}" ` +
    `and tempura.wasm "${right[at]}"`;
}

/** Why a beat is an edge, for the report. */
function edgeName(beat, oracle) {
  const { cut } = EDITS[oracle];
  if (launches(oracle).includes(beat)) return 'a launch';
  const named = [
    [cut, 'the cut'],
    [cut + 4, 'cut + 4'],
    [cut + 6.5, 'cut + 6.5'],
    [cut + 14.5, 'cut + 14.5'],
  ];
  const exact = named.find(([at]) => at === beat);
  if (exact) return exact[1];
  if (beat === 8 || beat === 24) return 'a cue';
  return EARLY.includes(beat) ? 'before the first launch' : 'a tempo break';
}

/**
 * Where to ask the oracle of one edit: every exact probe of the fixture
 * that names the edit, and one tick before, on and after each of its
 * edges. A tick past `:dur` is only asked when the transport holds, and
 * then against the frame at `:dur` itself.
 *
 * @typedef {{ exact: number, edge: number, held: number, unevaluated: number }} ProbeCount
 * @param {string} oracle
 * @param {ReturnType<typeof readScore>} score
 * @param {typeof points} fixture
 * @returns {{ list: object[], count: ProbeCount }}
 */
function oracleProbes(oracle, score, fixture) {
  const grid = fixture.musicalTicksPerBeat;
  const { cut } = EDITS[oracle];
  const first = launches(oracle)[0];
  // check.mjs's discipline: a beat is rounded back onto the tick it names.
  const onGrid = (beat) => Math.round(beat * grid) / grid;
  const durTick = score.transport?.dur?.tick ?? null;
  const holds = score.transport?.end === 'hold';
  /** @type {{ tick: number, beat: number, fields: object, label: string, idle: boolean }[]} */
  const list = [];
  /** @type {ProbeCount} */
  const count = { exact: 0, edge: 0, held: 0, unevaluated: 0 };

  // `fields` is left out where the oracle's own answer is the expected
  // one, as it is for every edge.
  const probe = (tick, label, fields, beat = onGrid(tick / grid)) => {
    const past = durTick !== null && tick > durTick;
    if (past && !holds) return false;
    if (!past) {
      list.push({
        tick,
        beat,
        fields: fields ?? expectAt(oracle, beat),
        label,
        idle: tick < first * grid,
      });
      return true;
    }
    // Under :end hold the driver answers a tick past :dur with the frame
    // at :dur. Observed on pacer 0.1.0 from one tick to ten bars past the
    // end, every target holding the value it had at the end.
    const end = onGrid(durTick / grid);
    list.push({
      tick,
      beat: end,
      fields: expectAt(oracle, end),
      label: `${label}, past :dur where the transport holds`,
      idle: false,
    });
    count.held += 1;
    return true;
  };

  for (const { edit, beat, ...fields } of fixture.exactTicks) {
    if (edit !== oracle) continue;
    const asked = probe(Math.round(beat * grid), `exact probe ${beat}b`, fields, onGrid(beat));
    if (asked) count.exact += 1;
  }

  const early = EARLY.filter((beat) => beat <= first - 3);
  const everyEdge = [
    ...early,
    ...launches(oracle),
    cut,
    cut + 4,
    cut + 6.5,
    cut + 14.5,
    8,
    24,
    16,
    48,
    51,
    52,
  ];
  const edges = [...new Set(everyEdge)].sort((x, y) => x - y);
  const around = [
    [-1, 'the tick before'],
    [0, 'the tick on'],
    [1, 'the tick after'],
  ];
  for (const beat of edges) {
    const on = Math.round(beat * grid);
    for (const [step, when] of around) {
      if (on + step < 0) continue;
      if (probe(on + step, `${when} ${beat}b (${edgeName(beat, oracle)})`)) count.edge += 1;
      else count.unevaluated += 1;
    }
  }
  return { list, count };
}

/** Every way one probe's folded values leave the oracle, as lines. */
function foldDifferences(driver, probe, tolerance) {
  const at = `${probe.label}, tick ${probe.tick} (beat ${probe.beat})`;
  const folded = foldAt(driver, probe.tick);
  if (folded === null) return [`${at}: the driver answers nothing at this tick`];
  return differences(folded, probe.fields, tolerance).map((d) => {
    const idle =
      probe.idle && d.target.startsWith('jumpPacket')
        ? '. Before the first launch the idle lane must win'
        : '';
    const says = JSON.stringify(d.expected);
    const wrote = JSON.stringify(d.actual);
    return `${at}: ${d.target}: the oracle says ${says} and the score wrote ${wrote}${idle}`;
  });
}

/** One component of a folded write, by the oracle's own spelling of a
 * target: `recall`, or `jumpPacket[3]`. */
const component = (folded, target) => {
  const at = target.indexOf('[');
  if (at === -1) return folded[target];
  const vector = folded[target.slice(0, at)];
  return Array.isArray(vector) ? vector[Number(target.slice(at + 1, -1))] : undefined;
};

/** The brief's rows are pinned as numbers. They also have to be what the
 * oracle's rules say, or one of the two was edited alone. */
function checkBriefRows() {
  for (const [edit, row] of Object.entries(BRIEF_ROWS)) {
    const { cut } = EDITS[edit];
    assert.equal(row.cameraSettles, cut - 1, `${edit}: the brief's camera settles`);
    assert.deepEqual(row.launches, launches(edit), `${edit}: the brief's launches`);
    assert.deepEqual(row.pullback, [cut, cut + 4], `${edit}: the brief's pullback`);
    const changes = [cut + 6.5, cut + 14.5];
    assert.deepEqual(row.formationChanges, changes, `${edit}: the brief's formation changes`);
  }
}

/**
 * A case's document: a path, or — for a `recipe` case — what the edit engine
 * makes.
 *
 * @param {Case} c
 * @param {object} kit
 * @param {string} scratch
 * @param {(line: string) => void} log
 * @returns {Promise<{ file: string, made: object | null }>}
 */
async function documentOf(c, kit, scratch, log) {
  if (c.recipe === undefined) {
    const file = resolve(here, c.doc);
    assert.ok(existsSync(file), `${c.name} names no document at ${c.doc}`);
    return { file, made: null };
  }
  const made = await produce(c.recipe, { withAge: false, scratch, cli, kit });
  log(`  ${c.name}: ${RECIPES[c.recipe].ops.length} operation(s) by the CLI and by tempura.wasm, one document`);
  return { file: made.path, made };
}

/**
 * @typedef {{ name: string, doc?: string, recipe?: string, ageDoc?: string, undo?: boolean, twin: string, oracle: string }} Case
 */

/**
 * One case. Returns what the run keeps from it. Throws when anything in it
 * fails.
 *
 * @param {Case} c
 * @param {Awaited<ReturnType<typeof loadKit>>} kit
 * @param {string} scratch
 * @param {(line: string) => void} log
 * @returns {Promise<{ row?: object, count?: ProbeCount, age?: { probes: number, orders: number }, undone?: boolean, undoneAge?: { probes: number, orders: number } }>}
 */
async function runCase(c, kit, scratch, log) {
  const { file, made } = await documentOf(c, kit, scratch, log);

  // 2. It loads.
  const verdict = ask(cli, 'validate', file);
  if (verdict.status !== 0) assert.fail(`validate ${ended(verdict)}:\n${verdict.err.trim()}`);

  // The export both hosts print. The CLI's bytes are kept for the parity
  // comparison; the wasm's text is what a host hands to the driver.
  const exported = ask(cli, 'export-score', file);
  assert.ok(exported.status === 0, `export-score ${ended(exported)}:\n${exported.err.trim()}`);
  const native = text(exported.out);
  const wasm = await wasmScore(kit, readFileSync(file, 'utf8'));
  const wasmBytes = Buffer.from(wasm, 'utf8');

  // 3 to 9, each on its own so one failure does not hide the next.
  /** @type {[string, () => object | undefined | Promise<object | undefined>][]} */
  const steps = [
    [
      'native and wasm parity',
      () => {
        const clash = parityClash(exported.out, wasmBytes);
        assert.ok(
          clash === null,
          clash ? `the CLI and tempura.wasm print different scores: ${clash}` : '',
        );
      },
    ],
    [
      'twin',
      () => {
        const twin = path(c.twin);
        const found = compareScores(native, readFileSync(twin, 'utf8'));
        assert.ok(
          found.length === 0,
          `the export differs from its twin ${c.twin}:\n${listed(found)}`,
        );
      },
    ],
    [
      "the brief's table",
      () => {
        const row = briefRow(readScore(native));
        const pinned = BRIEF_ROWS[c.oracle];
        assert.ok(pinned, `${c.oracle} has no row in the brief's table`);
        const columns = ['Camera settles', 'Launches', 'Pullback', 'Formation changes'];
        const got = rowCells(row);
        const want = rowCells(pinned);
        const off = columns.flatMap((name, column) => {
          if (got[column] === want[column]) return [];
          return [`${name}: the export gives ${got[column]} and the table pins ${want[column]}`];
        });
        assert.ok(off.length === 0, `the brief's row for ${c.oracle}:\n${listed(off)}`);
        return { row };
      },
    ],
    [
      'folded values',
      async () => {
        assert.ok(EDITS[c.oracle], `${c.oracle} is not an edit the oracle knows`);
        const score = readScore(wasm);
        assert.equal(
          score.tpb,
          points.musicalTicksPerBeat,
          `the oracle counts ${points.musicalTicksPerBeat} ticks a beat and the export's meter ` +
            `[${score.meter.join(' ')}] has ${score.tpb}`,
        );
        const driver = await kit.Pacer.load(kit.wasm, wasm, { registries: REGISTRIES });
        assert.deepEqual(driver.diagnostics, [], 'pacer.wasm reports on the export');
        assert.ok(driver.ok, 'pacer.wasm does not arm the export');
        const probes = oracleProbes(c.oracle, score, points);
        const found = probes.list.flatMap((probe) =>
          foldDifferences(driver, probe, points.tolerance),
        );
        assert.ok(found.length === 0, `the folded values leave the oracle:\n${listed(found)}`);
        return { count: probes.count };
      },
    ],
    [
      'the packet-only regression',
      () => {
        // The first release must work with existing packet triggers: a
        // score without an age bind spells no `:output` anywhere, and no
        // header line an older runtime would be told by.
        assert.equal(native.includes(':output'), false, 'the export spells a :output');
        assert.equal(native.includes('needs pacer'), false, 'the export says it needs a newer pacer');
      },
    ],
    [
      'the scalar age',
      async () => {
        // The absolute twins are literal documents and carry no age bind:
        // their edits are covered by the proposal's own cases, edit for
        // edit, through the same oracles.
        if (c.recipe === undefined && c.ageDoc === undefined) return {};
        // The same document with the age bind, made the same way.
        let withAge;
        if (c.recipe !== undefined) {
          withAge = (await produce(c.recipe, { withAge: true, scratch, cli, kit })).text;
        } else {
          withAge = readFileSync(fileURLToPath(repo(c.ageDoc)), 'utf8');
        }
        return { age: await proveAge(kit, await wasmScore(kit, withAge), c.oracle, points) };
      },
    ],
    [
      "the brief's sentences",
      async () => {
        const sentences = SENTENCES[c.oracle] ?? [];
        if (sentences.length === 0) return {};
        const driver = await kit.Pacer.load(kit.wasm, wasm, { registries: REGISTRIES });
        const off = sentences.flatMap(([beat, fields]) =>
          Object.entries(fields).flatMap(([target, want]) => {
            const got = component(foldAt(driver, Math.round(beat * PACER_BEAT)), target);
            return got === want ? [] : [`at ${beat}b: ${target} must be exactly ${want}, and the driver wrote ${got}`];
          }),
        );
        assert.ok(off.length === 0, `the brief's sentences for ${c.oracle}:\n${listed(off)}`);
        return {};
      },
    ],
    [
      'undo',
      async () => {
        if (!c.undo) return {};
        // The undone document, rebuilt by a new process and a new instance,
        // is the baseline again — the age included.
        const { age } = await proveUndo(c.recipe, made, { scratch, cli, kit });
        return { undone: true, undoneAge: age };
      },
    ],
  ];

  /** @type {string[]} */
  const problems = [];
  /** @type {{ row?: object, count?: ProbeCount, age?: object, undone?: boolean, undoneAge?: { probes: number, orders: number } }} */
  const detail = {};
  for (const [label, step] of steps) {
    try {
      Object.assign(detail, await step());
    } catch (error) {
      problems.push(`${label}:\n${messageOf(error)}`);
    }
  }
  if (problems.length > 0) {
    assert.fail(`\n${problems.map((problem) => indent(problem, '    ')).join('\n')}`);
  }

  const { exact, edge, unevaluated } = detail.count ?? {};
  const probed =
    detail.age === undefined
      ? `${exact} exact probes and ${edge} edge probes`
      : `${exact} exact probes, ${edge} edge probes and ${detail.age.probes} age probes ` +
        `in ${detail.age.orders} seek orders`;
  const undone =
    detail.undone === true
      ? `; undo restores the transaction, a stale undo is refused, and the undone document ` +
        `rebuilds to the baseline (${detail.undoneAge.probes} age probes)`
      : '';
  log(`PASS ${c.name}  (${probed} through pacer.wasm${undone})`);
  if (unevaluated) {
    log(
      `  ${unevaluated} ticks past :dur were not evaluated, ` +
        "because the transport's :end is not hold",
    );
  }
  return detail;
}

/**
 * Every case, in table order, and the lines a run prints.
 *
 * @param {{ cases?: readonly Case[], log?: (line: string) => void }} [options]
 * @returns {Promise<{ passed: string[], failed: string[] }>}
 */
export async function run({ cases = CASES, log = (line) => console.log(line) } = {}) {
  const tally = { passed: [], failed: [] };
  const fail = (name, message) => {
    tally.failed.push(name);
    log(`FAIL ${name}: ${message}`);
  };

  if (!existsSync(cli)) {
    fail('cli', `there is no CLI at ${cli}. Build it, or point TEMPURA at one.`);
    return tally;
  }
  checkBriefRows();
  let kit;
  try {
    kit = await loadKit();
  } catch (error) {
    fail('driver', messageOf(error));
    return tally;
  }

  // Which driver is about to answer.
  const matches = pacerPin.wasmSha256 === kit.sha256;
  const verdict = matches ? 'equal to' : 'NOT equal to';
  log(`driver: pacer.wasm sha256 ${kit.sha256}, ${verdict} pacer-pin.json`);
  log(
    `        ${pacerPin.name} ${pacerPin.version} at ${pacerPin.commit.slice(0, 7)}, ` +
      `the published release, from ${kit.wasmPath}`,
  );
  log(
    `        schema/pacer.sjon in this repository mirrors ${MIRRORED_MANIFEST}'s manifest. ` +
      `The folded values are the ${pacerPin.version} driver's.`,
  );
  if (!matches) {
    fail(
      'driver identity',
      `pacer.wasm is ${kit.sha256} and pacer-pin.json pins ${pacerPin.wasmSha256}. ` +
        'The folded values below come from a driver nobody pinned.',
    );
  }
  log("PASS the brief's table agrees with the oracle's cut and launches");

  // Where the edited documents are rebuilt. Left behind only when asked.
  const named = process.env.TIDE_SCRATCH;
  const scratch = named ?? mkdtempSync(join(tmpdir(), 'tide-accept-'));
  mkdirSync(scratch, { recursive: true });

  /** @type {[string, string[]][]} */
  const rows = [];
  try {
    for (const c of cases) {
      try {
        const detail = await runCase(c, kit, scratch, log);
        tally.passed.push(c.name);
        if (detail.row) rows.push([c.name, rowCells(detail.row)]);
      } catch (error) {
        fail(c.name, messageOf(error));
      }
    }
  } finally {
    if (named === undefined) rmSync(scratch, { recursive: true, force: true });
  }

  if (rows.length > 0) {
    const head = ['Edit', 'Camera settles', 'Launches', 'Pullback', 'Formation changes'];
    const lines = rows.map(([name, cells]) => [name, ...cells]);
    const widths = head.map((_, column) =>
      Math.max(head[column].length, ...lines.map((cells) => cells[column].length)),
    );
    const line = (cells) =>
      cells
        .map((cell, column) => cell.padEnd(widths[column]))
        .join('  ')
        .trimEnd();
    log("The brief's table, read off each export:");
    log(`  ${line(head)}`);
    for (const cells of lines) log(`  ${line(cells)}`);
  }

  log(`accept: ${tally.passed.length} passed, ${tally.failed.length} failed`);
  return tally;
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
  const unknown = process.argv.slice(2);
  if (unknown.length > 0) {
    console.error(
      `usage: node docs/plans/tide/accept.mjs\n` +
        `accept.mjs: unknown argument ${unknown.join(', ')}`,
    );
    process.exit(2);
  }
  const tally = await run();
  process.exitCode = tally.failed.length > 0 ? 1 : 0;
}
