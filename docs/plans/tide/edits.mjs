// The Tide edits, produced by the edit engine on both hosts.
//
// The acceptance table's second and third rows, and the renamed and reordered
// Close, are not files. They are what `tempura edit` makes of the proposal —
// rebuilt on every run, in a scratch directory, with nothing cached — and the
// same operations through tempura.wasm must print the same document.
//
//   chorus start only → 26   one retime on the section; every form written
//                             against it follows with no text of its own
//   repeat only → 2          one resize on the placement's :repeat
//   Close → Intake           ONE transaction: the rename follows every
//                             reference, then the declaration moves after
//                             chorus — planned over the document the first
//                             operation produced. Undo restores the document
//                             the transaction started from, and only while the
//                             document is still the one it left; rebuilt by a
//                             new process and a new instance, that document
//                             is the baseline again.
//
// Each edit is also produced from the proposal WITH the scalar age bind
// (`src/cli/testdata/place-age.sjon`), so the age proof covers every edit.
//
// accept.mjs imports `produce` and `proveUndo`. On its own:
//
//   node docs/plans/tide/edits.mjs
//
// it makes every recipe both ways and checks what needs no case bookkeeping:
// that the document loads, exports to its absolute twin, and — with the age
// bind — that the scalar age is the packet's fourth component bit for bit.

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { proveAge } from './age-proof.mjs';
import { ask, loadKit, path, repo, wasmScore } from './kit.mjs';
import { BRIEF_ROWS, briefRow, compareScores, readScore, rowCells } from './score-text.mjs';

// tempura's grid: one beat of 4/4, in ticks. Every position an operation
// names is one of these.
const GRID_BEAT = 46_126_080;
const grid = (beat) => Math.round(beat * GRID_BEAT);

/** The design input, and the same document with the scalar age bind
 * (repo-relative for the second: it is a CLI fixture). */
export const PROPOSAL = 'proposed.sjon';
export const AGE_SOURCE = 'src/cli/testdata/place-age.sjon';

/** The chorus section where it opens, 24b, and nothing else on that beat:
 * one tick inside its onset. */
const chorusAt24 = Object.freeze({ kinds: ['section'], range: [grid(24), grid(24) + 1] });

/** What makes each edit, in the `--op` grammar. A `transaction` recipe is
 * applied as one: all of its operations or none. */
export const RECIPES = Object.freeze({
  'proposed-cut-26': Object.freeze({
    transaction: false,
    ops: Object.freeze([Object.freeze({ op: 'retime', sel: chorusAt24, to: grid(26) })]),
  }),
  'proposed-repeat-2': Object.freeze({
    transaction: false,
    ops: Object.freeze([Object.freeze({ op: 'resize', sel: Object.freeze({ kinds: ['place'] }), repeat: 2 })]),
  }),
  'proposed-rename-close': Object.freeze({
    transaction: true,
    ops: Object.freeze([
      Object.freeze({ op: 'rename', what: 'section', from: 'close', to: 'intake' }),
      Object.freeze({ op: 'reorder', what: 'section', name: 'intake', after: 'chorus' }),
    ]),
  }),
});

/** One further edit, for the stale-undo proof: the first cue one tick later.
 * It changes the document and nothing the record knows. */
const NUDGE = Object.freeze({
  op: 'nudge',
  sel: Object.freeze({ kinds: ['cue'], range: [grid(8), grid(8) + 1] }),
  ticks: 1,
});

/** `Diag.Code`'s variants in ordinal order, read from the enum itself: a
 * decoded diagnostic carries its code as the ordinal, and the enum is
 * append-only, so a proof that wants to name a code reads it here rather
 * than hard-coding a number. */
const DIAG_CODES = (() => {
  const src = readFileSync(fileURLToPath(repo('src/Diag.zig')), 'utf8');
  const body = src.slice(src.indexOf('pub const Code = enum(u16) {'));
  return [...body.slice(0, body.indexOf('\n};')).matchAll(/^ {4}([a-z][a-z0-9_]*),$/gm)].map((m) => m[1]);
})();

/** A diagnostic code's ordinal, by name. */
const diagCode = (name) => {
  const at = DIAG_CODES.indexOf(name);
  assert.ok(at >= 0, `src/Diag.zig has no code named ${name}`);
  return at;
};

/** A document's revision as tempura spells it: the SHA-256 of its bytes,
 * in lowercase hex. */
const sha256 = (text) => createHash('sha256').update(text).digest('hex');

/** A CLI export's score, without the banner line that names its file —
 * check.mjs's own comparison, cue comments kept. */
const scoreBody = (text) => text.slice(text.indexOf('(transport ')).trim();

const text = (buffer) => buffer.toString('utf8');
const ended = (run) => (run.signal ? `is killed by ${run.signal}` : `exits ${run.status}`);

/** A tempura.wasm instance holding `source`, loaded clean. */
async function instance(kit, source) {
  const { Tempura } = await import(pathToFileURL(repo('npm/tempura/src/index.js').pathname).href);
  const t = await Tempura.instantiate(kit.tempuraWasm);
  t.reload(source);
  assert.equal(t.ok, true, `tempura.wasm does not load the document: ${JSON.stringify(t.diagnostics)}`);
  return t;
}

/**
 * One edit, made by the CLI and by tempura.wasm, which must print one
 * document.
 *
 * @param {string} name - the recipe, and the stem of what it writes
 * @param {{ withAge: boolean, scratch: string, cli: string, kit: object }} options
 * @returns {Promise<{ name: string, path: string, text: string, before: string, source: string, record: string | null, withAge: boolean }>}
 */
export async function produce(name, { withAge, scratch, cli, kit }) {
  const recipe = RECIPES[name];
  assert.ok(recipe, `${name} is not a recipe`);
  const source = fileURLToPath(withAge ? repo(AGE_SOURCE) : path(PROPOSAL));
  const before = readFileSync(source, 'utf8');
  const stem = join(scratch, withAge ? `${name}-age` : name);
  const native = `${stem}.sjon`;
  const record = `${stem}.record.json`;

  // Native: one operation, or the recipe's operations as one transaction
  // with the record its undo needs.
  const run = recipe.transaction
    ? ask(cli, 'edit', source, '--ops', JSON.stringify(recipe.ops), '--record', record, '-o', native)
    : ask(cli, 'edit', source, '--op', JSON.stringify(recipe.ops[0]), '-o', native);
  assert.ok(run.status === 0, `tempura edit ${ended(run)}:\n${text(run.err).trim()}`);
  const edited = readFileSync(native, 'utf8');

  // The wasm: the same operations, the same document.
  const t = await instance(kit, before);
  if (recipe.transaction) {
    const applied = t.applyTransaction(recipe.ops);
    assert.ok(applied.ok, `tempura.wasm refuses the transaction: ${JSON.stringify(applied.diagnostics)}`);
  } else {
    const applied = t.apply(recipe.ops[0]);
    assert.ok(applied.ok, `tempura.wasm refuses the operation: ${JSON.stringify(applied.diagnostics)}`);
  }
  assert.equal(t.text, edited, `${name}: the CLI and tempura.wasm print different documents`);
  return {
    name,
    path: native,
    text: edited,
    before,
    source,
    record: recipe.transaction ? record : null,
    withAge,
  };
}

/**
 * Undo, on both hosts, for one product of a transaction recipe: the record
 * puts back the document the transaction started from, byte for byte;
 * rebuilt with nothing carried over — a new process for the CLI, a new
 * instance for tempura.wasm — that document prints its source's score again;
 * and once the document has moved on, the same record is refused and changes
 * nothing.
 *
 * @param {Awaited<ReturnType<typeof produce>>} produced - a transaction's own result
 * @param {{ scratch: string, cli: string, kit: object }} options
 * @param {string} stem - tells this product's files from another's
 * @returns {Promise<{ score: string, rebuilt: string }>} the undone document's score — from a fresh tempura.wasm instance, and from a new CLI process
 */
async function undoOnce(produced, { scratch, cli, kit }, stem) {
  const recipe = RECIPES[produced.name];
  assert.equal(recipe.transaction, true, 'undo is proven over a transaction');
  assert.ok(produced.record, 'the transaction left a record');

  // Native: the record restores what the transaction started from.
  const restored = ask(cli, 'edit', produced.path, '--undo', produced.record);
  assert.ok(restored.status === 0, `tempura edit --undo ${ended(restored)}:\n${text(restored.err).trim()}`);
  const undoneText = text(restored.out);
  assert.equal(undoneText, produced.before, 'the record did not restore the document it started from');

  // A revision is the SHA-256 of a document's bytes, as this process
  // hashes them: the record names the two documents the transaction had,
  // and neither more nor less.
  const record = JSON.parse(readFileSync(produced.record, 'utf8'));
  assert.deepEqual(
    { before: record.before, after: record.after },
    { before: sha256(produced.before), after: sha256(produced.text) },
    'the record does not name the revisions of the documents it was written for',
  );

  // The wasm: the transaction, then its undo, each answered by the revision
  // the record names.
  const t = await instance(kit, produced.before);
  assert.equal(t.revision(), record.before);
  assert.ok(t.applyTransaction(recipe.ops).ok, JSON.stringify(t.diagnostics));
  assert.equal(t.revision(), record.after);
  const undone = t.undo();
  assert.equal(undone.ok, true, `tempura.wasm refuses the undo: ${JSON.stringify(undone.diagnostics)}`);
  assert.equal(t.text, produced.before);
  assert.equal(t.revision(), record.before);

  // Then the document moves on by one edit, and the same record no longer
  // applies: refused, said, and nothing written. The wasm's instance is a
  // new one — it holds the committed transaction and nothing else.
  const moved = join(scratch, `${stem}moved.sjon`);
  const nudged = join(scratch, `${stem}nudged.sjon`);
  copyFileSync(produced.path, moved);
  const further = ask(cli, 'edit', moved, '--op', JSON.stringify(NUDGE), '-o', nudged);
  assert.ok(further.status === 0, `tempura edit ${ended(further)}:\n${text(further.err).trim()}`);
  const stale = ask(cli, 'edit', nudged, '--undo', produced.record);
  assert.ok(stale.status === 1, `a stale undo ${ended(stale)} instead of being refused:\n${text(stale.err).trim()}`);
  assert.match(text(stale.err), /plan_stale/);

  const past = await instance(kit, produced.before);
  assert.ok(past.applyTransaction(recipe.ops).ok, JSON.stringify(past.diagnostics));
  assert.ok(past.apply(NUDGE).ok, JSON.stringify(past.diagnostics));
  const after = past.text;
  const refused = past.undo();
  assert.equal(refused.ok, false, 'tempura.wasm undid a transaction the document had moved past');
  assert.ok(
    refused.diagnostics.some((d) => d.code === diagCode('plan_stale')),
    `tempura.wasm refuses the stale undo, but not with plan_stale: ${JSON.stringify(refused.diagnostics)}`,
  );
  assert.equal(past.text, after, 'a refused undo changed the document');

  // Rebuilt with nothing carried over. The CLI's is a new process on the
  // undone file; tempura.wasm's is `wasmScore`, a new instance on the undone
  // text. Either prints what the document's source prints. The CLI's first
  // line names its file, so its comparison starts where check.mjs's does;
  // the wasm names no file, so its text is compared whole.
  const undonePath = join(scratch, `${stem}undone.sjon`);
  writeFileSync(undonePath, undoneText);
  const source = ask(cli, 'export-score', produced.source);
  assert.ok(source.status === 0, `tempura export-score ${ended(source)}:\n${source.err.trim()}`);
  const rebuilt = ask(cli, 'export-score', undonePath);
  assert.ok(rebuilt.status === 0, `tempura export-score of the undone document ${ended(rebuilt)}:\n${rebuilt.err.trim()}`);
  assert.equal(
    scoreBody(text(rebuilt.out)),
    scoreBody(text(source.out)),
    'the CLI does not rebuild the undone document to the score its source prints',
  );
  const score = await wasmScore(kit, undoneText);
  assert.equal(
    score,
    await wasmScore(kit, produced.before),
    'tempura.wasm does not rebuild the undone document to the score its source prints',
  );
  return { score, rebuilt: text(rebuilt.out) };
}

/**
 * Undo, proven over a transaction recipe made both ways. Without the age
 * bind the undone document is the design input again, and what a fresh
 * process and a fresh instance make of it answers to the baseline's absolute
 * twin. With the age bind the same transaction and the same undo put the age
 * back to the baseline's: -1 before the first launch, 0 at every onset, and
 * holding at 13 after the last.
 *
 * @param {string} name - a transaction recipe
 * @param {Awaited<ReturnType<typeof produce>>} produced - the recipe's own result, without the age bind
 * @param {{ scratch: string, cli: string, kit: object }} options
 * @returns {Promise<{ age: { probes: number, orders: number } }>}
 */
export async function proveUndo(name, produced, { scratch, cli, kit }) {
  assert.equal(produced.withAge, false, 'the undo proof starts from the document without the age bind');
  const twin = fileURLToPath(path('expected/baseline.score.sjon'));
  const plain = await undoOnce(produced, { scratch, cli, kit }, '');

  // The undone design input is the baseline: a new process's export of the
  // undone file answers to the absolute twin, cue comments and all.
  const found = compareScores(plain.rebuilt, readFileSync(twin, 'utf8'));
  assert.ok(
    found.length === 0,
    `the undone document does not rebuild to the baseline twin:\n  ${found.slice(0, 8).join('\n  ')}`,
  );

  // With the age bind: the same transaction, the same undo, and the age is
  // the baseline's again.
  const aged = await produce(name, { withAge: true, scratch, cli, kit });
  const { score } = await undoOnce(aged, { scratch, cli, kit }, 'age-');
  const points = JSON.parse(readFileSync(path('score-points.json'), 'utf8'));
  return { age: await proveAge(kit, score, 'baseline', points) };
}

// ---------------------------------------------------------------------------
// On its own
// ---------------------------------------------------------------------------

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
  if (args.some((arg) => !Object.hasOwn(RECIPES, arg))) {
    console.error(`usage: node docs/plans/tide/edits.mjs [${Object.keys(RECIPES).join(' | ')}]`);
    process.exit(2);
  }
  const cli = process.env.TEMPURA || fileURLToPath(repo('zig-out/bin/tempura'));
  const points = JSON.parse(readFileSync(path('score-points.json'), 'utf8'));
  // Each recipe's absolute twin and the oracle's name for it: the acceptance
  // table's rows, already pinned.
  const twins = {
    'proposed-cut-26': ['expected/alternate.score.sjon', 'alternate'],
    'proposed-repeat-2': ['expected/repeat-2.score.sjon', 'repeat-2'],
    'proposed-rename-close': ['expected/rename-close.score.sjon', 'rename-close'],
  };
  const scratch = process.env.TIDE_SCRATCH ?? mkdtempSync(join(tmpdir(), 'tide-edits-'));
  mkdirSync(scratch, { recursive: true });
  const keep = process.env.TIDE_SCRATCH !== undefined;
  const kit = await loadKit();
  const tally = { passed: [], failed: [] };
  try {
    for (const name of args.length > 0 ? args : Object.keys(RECIPES)) {
      try {
        const plain = await produce(name, { withAge: false, scratch, cli, kit });
        const verdict = ask(cli, 'validate', plain.path);
        assert.ok(verdict.status === 0, `validate ${ended(verdict)}:\n${text(verdict.err).trim()}`);
        const exported = ask(cli, 'export-score', plain.path);
        assert.ok(exported.status === 0, `export-score ${ended(exported)}:\n${text(exported.err).trim()}`);
        const [twin, oracle] = twins[name];
        const found = compareScores(text(exported.out), readFileSync(path(twin), 'utf8'));
        assert.ok(found.length === 0, `the export differs from its twin ${twin}:\n  ${found.slice(0, 8).join('\n  ')}`);
        const row = rowCells(briefRow(readScore(text(exported.out))));
        assert.deepEqual(row, rowCells(BRIEF_ROWS[oracle]), "the brief's table");

        const aged = await produce(name, { withAge: true, scratch, cli, kit });
        const { probes, orders } = await proveAge(kit, await wasmScore(kit, aged.text), oracle, points);
        let undone = '';
        if (RECIPES[name].transaction) {
          const { age } = await proveUndo(name, plain, { scratch, cli, kit });
          undone =
            '; undo restores it, a stale undo is refused, and the undone document rebuilds ' +
            `to the baseline, age included (${age.probes} age probes)`;
        }
        console.log(`PASS ${name}  (${probes} age probes in ${orders} seek orders through pacer.wasm${undone})`);
        tally.passed.push(name);
      } catch (error) {
        console.log(`FAIL ${name}: ${error instanceof assert.AssertionError ? error.message : (error.stack ?? String(error))}`);
        tally.failed.push(name);
      }
    }
  } finally {
    if (!keep) rmSync(scratch, { recursive: true, force: true });
  }
  console.log(`edits: ${tally.passed.length} passed, ${tally.failed.length} failed`);
  process.exitCode = tally.failed.length > 0 ? 1 : 0;
}
