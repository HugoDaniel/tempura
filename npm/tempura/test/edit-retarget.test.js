// `retarget` through the package: the relations a selection reaches
// re-pointed at another landmark, every offset as it was written. The
// edit is pinned natively in `src/edit/ops_native.zig` and step by step
// in `corpus/edit-retarget/`; what is under test here is that `./ops`
// reaches the same engine over the wasm and hands back the very bytes the
// CLI's `edit --op` writes (`src/cli/testdata/edit-tide-retarget*.txt`).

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

const SETTLE = '(keyframe :at (start close) :value 1)';
const PULLBACK = '(keyframe :at (end close -1b) :value 2.8 :ease in-out-sine))';
const SEA_TIME = ':expr (+ 17 (since (start close))))';

/** The proposal with lines re-spelled, and nothing else. */
const withLines = (pairs) => {
  let text = proposed;
  for (const [from, to] of pairs) {
    assert.equal(text.split(from).length, 2, `${from} is in the document once`);
    text = text.replace(from, to);
  }
  return text;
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

const zoom = () => ops.sel({ lanes: ['zoom'] });

/** The proposal, loaded clean. */
async function loaded() {
  const t = await Tempura.load(wasmBytes, proposed);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  return t;
}

test('ops.retarget builds the operation, and an edge only when one is asked', () => {
  assert.deepEqual(ops.retarget({ sel: zoom(), to: 'wide' }), {
    op: 'retarget',
    sel: { lanes: ['zoom'] },
    to: 'wide',
  });
  // An omitted field is ABSENT, not `undefined`: the grammar reads "every
  // relation" from a missing `edge`.
  assert.deepEqual(ops.retarget({ sel: zoom(), to: 'intake', edge: 'end' }), {
    op: 'retarget',
    sel: { lanes: ['zoom'] },
    to: 'intake',
    edge: 'end',
  });
});

test('retarget re-points both relations of a lane, and writes the bytes the CLI writes', async () => {
  const golden = cliGolden('edit-tide-retarget');
  assert.equal(golden.exit, 0);
  // The ask is the CLI's own: the builder spells it the way it was asked.
  assert.deepEqual(ops.retarget({ sel: zoom(), to: 'wide' }), golden.op);

  const t = await loaded();
  const planned = t.plan(golden.op);
  assert.deepEqual(planned.diagnostics, []);
  // Two writes, each the landmark token alone: a keyframe's `:at` is a
  // keyword's value, and the token is that form's first child.
  assert.equal(
    planned.actions,
    '[\n{"op":"replace","root":13,"path":[0,"at",0],"value":{"$sym":"wide"}},\n' +
      '{"op":"replace","root":13,"path":[1,"at",0],"value":{"$sym":"wide"}}\n]\n',
  );

  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(t.text, golden.stdout);
  assert.equal(
    t.text,
    withLines([
      [SETTLE, '(keyframe :at (start wide) :value 1)'],
      // The offset is the author's and stays: a beat before `wide` ends.
      [PULLBACK, '(keyframe :at (end wide -1b) :value 2.8 :ease in-out-sine))'],
    ]),
  );
});

test('an origin is re-pointed inside the expression of a formula lane, and nowhere else', async () => {
  const golden = cliGolden('edit-tide-retarget-origin');
  assert.equal(golden.exit, 0);
  const ask = ops.retarget({ sel: ops.sel({ lanes: ['sea-time'] }), to: 'chorus' });
  assert.deepEqual(ask, golden.op);

  const t = await loaded();
  const planned = t.plan(ask);
  assert.deepEqual(planned.diagnostics, []);
  // `close` sits under the `:expr` keyword, the second child of the
  // `(+ …)` and the first of the `(since …)`: four steps in.
  assert.equal(
    planned.actions,
    '[\n{"op":"replace","root":12,"path":["expr",1,0,0],"value":{"$sym":"chorus"}}\n]\n',
  );

  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(t.text, golden.stdout);
  assert.equal(t.text, withLines([[SEA_TIME, ':expr (+ 17 (since (start chorus))))']]));
});

test('an edge narrows the operation; a literal target is said, not touched', async () => {
  const t = await loaded();
  // `zoom`'s settle is a `(start …)`: not asked, so not written.
  const pullback = t.plan(ops.retarget({ sel: zoom(), to: 'wide', edge: 'end' }));
  assert.deepEqual(pullback.diagnostics, []);
  assert.equal(
    pullback.actions,
    '[\n{"op":"replace","root":13,"path":[1,"at",0],"value":{"$sym":"wide"}}\n]\n',
  );
  const applied = t.apply();
  assert.equal(applied.ok, true, JSON.stringify(applied.diagnostics));
  assert.equal(
    t.text,
    withLines([[PULLBACK, '(keyframe :at (end wide -1b) :value 2.8 :ease in-out-sine))']]),
  );

  // `shot` opens on `0b`, a literal: no relation to re-point. The plan
  // says it saw it — a note over the target itself — and the edit goes
  // through.
  const seen = t.plan(ops.retarget({ sel: ops.sel({ lanes: ['shot'] }), to: 'close' }));
  assert.equal(
    seen.actions,
    '[\n{"op":"replace","root":9,"path":[1,"at",0],"value":{"$sym":"close"}}\n]\n',
  );
  const [note] = seen.diagnostics;
  assert.equal(note.stage, 'operation');
  assert.equal(note.severity, 'info');
  assert.equal(note.code, diagCode('edit_range_empty'));
  assert.match(note.message, /^1 target\(s\) .*positioned literally/);
  assert.equal(
    t.text.slice(note.start, note.end),
    '(keyframe :at 0b :value 0 :ease hold)',
    'said over the target it left alone',
  );
  const noted = t.apply();
  assert.equal(noted.ok, true, JSON.stringify(noted.diagnostics));
  assert.match(t.text, /\(keyframe :at \(start close\) :value 1 :ease hold\)/);
  assert.match(t.text, /\(keyframe :at 0b :value 0 :ease hold\)/);
});

test('nothing to re-point is edit_range_empty, before anything is written', async () => {
  const t = await loaded();
  // Every relation `zoom` names already hangs off `close`.
  const asked = t.plan(ops.retarget({ sel: zoom(), to: 'close' }));
  assert.equal(asked.actions, '[]\n');
  const [diag] = asked.diagnostics;
  assert.equal(diag.stage, 'operation');
  assert.equal(diag.severity, 'error');
  assert.equal(diag.code, diagCode('edit_range_empty'));
  assert.match(diag.message, /^nothing to retarget: the selection names no relation/);

  // …and a selection whose every target is a literal is the same answer,
  // said with the count.
  const literal = ops.sel({ lanes: ['shot'], kinds: ['keyframe'], range: [0, 1] });
  const emptied = t.plan(ops.retarget({ sel: literal, to: 'wide' }));
  assert.equal(emptied.actions, '[]\n');
  const [counted] = emptied.diagnostics;
  assert.equal(counted.code, diagCode('edit_range_empty'));
  assert.match(counted.message, /^nothing to retarget: 1 target\(s\) .*positioned literally/);
  assert.equal(t.text, proposed, 'the document stands');
});

test('a landmark that is not there is edit_reference_dangling, and the document stands', async () => {
  const golden = cliGolden('edit-tide-retarget-dangling');
  assert.equal(golden.exit, 1);
  assert.equal(golden.stdout, '');
  const ask = ops.retarget({ sel: zoom(), to: 'intake' });
  assert.deepEqual(ask, golden.op);

  const t = await loaded();
  const planned = t.plan(ask);
  assert.equal(planned.actions, '[]\n');
  const [diag] = planned.diagnostics;
  assert.equal(diag.stage, 'operation');
  assert.equal(diag.severity, 'error');
  assert.equal(diag.code, diagCode('edit_reference_dangling'));
  // Said at the landmark token of the first relation it would have
  // rewritten; the CLI prints the same sentence under the same code.
  assert.equal(proposed.slice(diag.start, diag.end), 'close');
  assert.ok(
    golden.stderr.endsWith(`error edit_reference_dangling: ${diag.message}\n`),
    golden.stderr,
  );
  assert.equal(t.text, proposed, 'nothing was written');

  // The other landmark kind is asked by a cue's `:id`.
  const cue = t.plan(ops.retarget({ sel: ops.sel({ lanes: ['hit-time'] }), to: 'nope' }));
  const [noCue] = cue.diagnostics;
  assert.equal(noCue.code, diagCode('edit_reference_dangling'));
  assert.equal(proposed.slice(noCue.start, noCue.end), 'accent');
  assert.match(noCue.message, /^no cue has the id `nope`/);

  // Applied in one call — the CLI's own `edit --op` — it is refused there
  // too, and what was refused is what the plan said.
  const refused = t.apply(ask);
  assert.equal(refused.ok, false);
  assert.equal(refused.status, 1);
  assert.deepEqual(refused.diagnostics, [diag]);
  assert.equal(t.text, proposed);
});
