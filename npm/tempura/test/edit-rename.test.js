// `rename` following references, `remove` of a landmark relations still
// name, and `reorder` — through the package, on the Tide design input. The
// plan's own acceptance sentence, "Rename Close to Intake, retarget
// references, reorder its declaration and preserve values", is two
// operations here, each planned over the document the other left. The same
// edits are pinned natively in `src/edit/ops_native.zig` and step by step
// in `corpus/edit-rename-*`, `corpus/edit-remove-referenced` and
// `corpus/edit-reorder/`; what is under test here is that `./ops` reaches the
// same engine over the wasm and hands back the very bytes the CLI's
// `edit --op` writes (`src/cli/testdata/edit-tide-rename*.txt`,
// `edit-tide-reorder.txt`).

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
/** The design input with `close` renamed to `intake`: the CLI golden
 * `edit-tide-reorder` reads it, and the first test holds it to what the
 * rename writes. */
const renamed = readFileSync(fromRepo('src/cli/testdata/tide-renamed.sjon'), 'utf8');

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

/**
 * A CLI golden, read back as what the command was asked and what it
 * answered: its exit, the operation on its `--op`, and each stream's own
 * bytes. The native answer the wasm has to come to.
 *
 * @param {string} name
 */
function cliGolden(name) {
  const text = readFileSync(fromRepo(`src/cli/testdata/${name}.txt`), 'utf8');
  const out = /^--- stdout \((\d+) bytes\)\n/m.exec(text);
  const err = /^--- stderr \((\d+) bytes\)\n/m.exec(text);
  const op = /--op (\{.*\}) $/m.exec(text)?.[1];
  assert.ok(out && err && op, `${name}.txt is a text golden of one --op`);
  // The writer sets each stream off with one empty line of its own
  // (`tools/cli_golden.sh`), and says its length without that line.
  const stdout = text.slice(out.index + out[0].length, err.index);
  const stderr = text.slice(err.index + err[0].length);
  assert.equal(Buffer.byteLength(stdout), Number(out[1]) + 1, `${name}: stdout`);
  assert.equal(Buffer.byteLength(stderr), Number(err[1]) + 1, `${name}: stderr`);
  return {
    exit: Number(/^exit: (\d)$/m.exec(text)?.[1]),
    op: JSON.parse(op),
    stdout: stdout.slice(0, -1),
    stderr: stderr.slice(0, -1),
  };
}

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

/** The proposal, loaded clean. */
async function loaded(text = proposed) {
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  return t;
}

const renameClose = () => ops.rename({ what: 'section', from: 'close', to: 'intake' });
const reorderIntake = () => ops.reorder({ name: 'intake', after: 'chorus' });

test('ops.rename takes a cue by its :id, and ops.reorder exactly one side', () => {
  assert.deepEqual(ops.rename({ what: 'cue', from: 'accent', to: 'downbeat' }), {
    op: 'rename',
    what: 'cue',
    from: 'accent',
    to: 'downbeat',
  });
  // An omitted side is ABSENT, not `undefined`: the grammar reads "exactly
  // one" from a missing key.
  assert.deepEqual(reorderIntake(), {
    op: 'reorder',
    what: 'section',
    name: 'intake',
    after: 'chorus',
  });
  assert.deepEqual(ops.reorder({ name: 'wide', before: 'chorus' }), {
    op: 'reorder',
    what: 'section',
    name: 'wide',
    before: 'chorus',
  });
});

test('rename follows every relation naming the landmark, and writes the bytes the CLI writes', async () => {
  const golden = cliGolden('edit-tide-rename');
  assert.equal(golden.exit, 0);
  // The ask is the CLI's own: the builder spells it the way it was asked.
  assert.deepEqual(renameClose(), golden.op);

  const t = await loaded();
  const planned = t.plan(golden.op);
  assert.deepEqual(planned.diagnostics, []);
  // Five writes, in document order: `wide`'s `:until`, the declaration's
  // `:name`, `sea-time`'s origin, and `zoom`'s two keyframes. Each relation
  // is its landmark TOKEN alone, so every offset is carried as written.
  assert.equal(
    planned.actions,
    '[\n{"op":"replace","root":6,"path":["until",0],"value":{"$sym":"intake"}},\n' +
      '{"op":"set_keyword","root":7,"path":[],"key":"name","value":{"$sym":"intake"}},\n' +
      '{"op":"replace","root":12,"path":["expr",1,0,0],"value":{"$sym":"intake"}},\n' +
      '{"op":"replace","root":13,"path":[0,"at",0],"value":{"$sym":"intake"}},\n' +
      '{"op":"replace","root":13,"path":[1,"at",0],"value":{"$sym":"intake"}}\n]\n',
  );

  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(t.text, golden.stdout);
  // …and that document is the fixture the reorder golden reads.
  assert.equal(t.text, renamed);
  assert.equal(t.text.includes('close'), false, 'the old name is gone everywhere');
  assert.match(t.text, /:expr \(\+ 17 \(since \(start intake\)\)\)\)/);
  assert.match(t.text, /\(keyframe :at \(end intake -1b\) :value 2\.8/);
});

test('a cue is renamed by its :id, and its display :name stays', async () => {
  const t = await loaded();
  const applied = t.apply(ops.rename({ what: 'cue', from: 'accent', to: 'downbeat' }));
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(
    t.text,
    proposed
      .replace(
        '(cue :id accent :name "Drum accent" :at 24b)',
        '(cue :id downbeat :name "Drum accent" :at 24b)',
      )
      .replace(':expr (since (at-cue accent)))', ':expr (since (at-cue downbeat)))'),
  );
});

test('a name another form holds is edit_name_taken, and the document stands', async () => {
  const golden = cliGolden('edit-tide-rename-taken');
  assert.equal(golden.exit, 1);
  assert.equal(golden.stdout, '');
  const ask = ops.rename({ what: 'section', from: 'close', to: 'chorus' });
  assert.deepEqual(ask, golden.op);

  const t = await loaded();
  const planned = t.plan(ask);
  assert.equal(planned.actions, '[]\n');
  const [diag] = planned.diagnostics;
  assert.equal(diag.stage, 'operation');
  assert.equal(diag.severity, 'error');
  assert.equal(diag.code, diagCode('edit_name_taken'));
  // Said at the form that holds the taken name: the chorus's declaration.
  assert.equal(proposed.slice(diag.start, diag.end), '(section :name chorus :at 24b :until 52b)');
  assert.ok(golden.stderr.endsWith(`error edit_name_taken: ${diag.message}\n`), golden.stderr);
  assert.equal(t.text, proposed, 'nothing was written');

  // The other kinds the loader makes unique answer the same way.
  for (const [asked, holds] of [
    [
      ops.rename({ what: 'cue', from: 'accent', to: 'call' }),
      '(cue :id call :name "First call" :at 8b)',
    ],
    [
      ops.rename({ what: 'lane', from: 'launch', to: 'return-home' }),
      '(lane :name return-home :kind curve',
    ],
  ]) {
    const refused = t.plan(asked);
    assert.equal(refused.actions, '[]\n');
    assert.equal(refused.diagnostics[0].code, diagCode('edit_name_taken'));
    assert.ok(
      proposed.slice(refused.diagnostics[0].start, refused.diagnostics[0].end).startsWith(holds),
    );
  }
});

test('a landmark that relations still name is not removed — edit_reference_in_use', async () => {
  const golden = cliGolden('edit-tide-remove-referenced');
  assert.equal(golden.exit, 1);
  assert.equal(golden.stdout, '');
  const ask = ops.remove({
    sel: ops.sel({ kinds: ['section'], range: [24 * 46126080, 24 * 46126080 + 1] }),
  });
  assert.deepEqual(ask, golden.op);

  const t = await loaded();
  const planned = t.plan(ask);
  assert.equal(planned.actions, '[]\n');
  const [diag] = planned.diagnostics;
  assert.equal(diag.code, diagCode('edit_reference_in_use'));
  // The count, then the first of them in document order, each as it is
  // spelled and the form that holds it.
  assert.equal(
    diag.message,
    '9 relation(s) still name section `chorus` and would be left pointing at nothing: ' +
      "(start chorus) on section `close`'s :until; (start chorus) on lane `shot`; " +
      '(start chorus) and (start chorus 4b) on lane `release-view`; and 5 more',
  );
  assert.equal(proposed.slice(diag.start, diag.end), '(section :name chorus :at 24b :until 52b)');
  assert.ok(
    golden.stderr.endsWith(`error edit_reference_in_use: ${diag.message}\n`),
    golden.stderr,
  );
  assert.equal(t.text, proposed, 'nothing was written');
});

test('reorder moves the declaration over the renamed document, and the score is that of the absolute twin', async () => {
  const golden = cliGolden('edit-tide-reorder');
  assert.equal(golden.exit, 0);
  assert.deepEqual(reorderIntake(), golden.op);

  // As a host does between two operations: the rename, then the reorder
  // planned over the document the rename left — the same instance.
  const t = await loaded();
  const first = t.apply(renameClose());
  assert.equal(first.ok, true, JSON.stringify(first.diagnostics));
  const planned = t.plan(reorderIntake());
  assert.deepEqual(planned.diagnostics, []);
  assert.equal(
    planned.actions,
    '[\n{"op":"remove_root","index":7},\n' +
      '{"op":"insert_root","index":8,"value":{"$form":"section","name":{"$sym":"intake"},' +
      '"at":{"$num":[16,"b"]},"until":{"$form":"start","$children":[{"$sym":"chorus"}]}}}\n]\n',
  );
  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(t.text, golden.stdout);
  // …and the same ask over the fixture the golden reads comes to the same
  // bytes: the fixture IS the rename's output.
  const fromFixture = await loaded(renamed);
  assert.equal(fromFixture.apply(reorderIntake()).ok, true);
  assert.equal(fromFixture.text, t.text);

  // The declarations read wide, chorus, intake, the lanes are where they
  // were, and not one value moved: the export is the renamed twin's score.
  const sections = t.text
    .split('\n')
    .filter((line) => line.startsWith('(section '))
    .map((line) => /:name (\S+)/.exec(line)?.[1]);
  assert.deepEqual(sections, ['wide', 'chorus', 'intake']);
  const score = t.exportScore();
  assert.notEqual(score, null, JSON.stringify(t.diagnostics));
  const twin = readFileSync(fromRepo('docs/plans/tide/expected/rename-close.score.sjon'), 'utf8');
  assert.equal(fromTransport(score), fromTransport(twin));
});
