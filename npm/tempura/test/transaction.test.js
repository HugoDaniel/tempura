// The transaction and its undo, through the package, on the Tide design
// input: the acceptance's "Rename Close to Intake, retarget references,
// reorder its declaration and preserve values" as ONE transaction whose
// second operation names what its first made, and the undo that puts the
// original back byte for byte. The same transaction is pinned natively in
// `src/edit/transaction.zig`, and its document is the corpus case
// `corpus/tide-rename-close-proposed`. What is under test here is that
// `tempura.wasm` reaches the same engine and prints, for the whole flow,
// the documents the CLI prints (`src/cli/testdata/edit-tide-transaction*.txt`
// and the record `tide-transaction.record.json` it undoes).

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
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

/** A revision as a host computes one, with nothing but the text. */
const sha256 = (text) => createHash('sha256').update(text, 'utf8').digest('hex');

/**
 * One stream of a CLI golden, read back without the empty line the writer
 * sets after it (`tools/cli_golden.sh`), checked against the length the
 * golden names.
 *
 * @param {string} name
 * @param {'stdout' | 'stderr'} stream
 */
function streamOf(name, stream) {
  const text = readFileSync(fromRepo(`src/cli/testdata/${name}.txt`), 'utf8');
  const head = new RegExp(`^--- ${stream} \\((\\d+) bytes\\)\\n`, 'm').exec(text);
  assert.ok(head, `${name}.txt names its ${stream}`);
  const rest = text.slice(head.index + head[0].length);
  const end = rest.search(/^--- (stdout|stderr) \(/m);
  const body = end < 0 ? rest : rest.slice(0, end);
  assert.equal(Buffer.byteLength(body), Number(head[1]) + 1, `${name}: ${stream}`);
  return body.slice(0, -1);
}

/** The proposal, loaded clean. */
async function loaded(text = proposed) {
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, true, JSON.stringify(t.diagnostics));
  return t;
}

const TIDE = [
  ops.rename({ what: 'section', from: 'close', to: 'intake' }),
  ops.reorder({ name: 'intake', after: 'chorus' }),
];
/** A second step that resolves to nothing: there is no lane called `nope`. */
const RESOLVES_NOTHING = ops.retime({ sel: ops.sel({ lanes: ['nope'] }), delta: 1 });
/** One further edit, for the stale-undo proof: the first cue one tick later. */
const NUDGE = ops.retime({
  sel: ops.sel({ kinds: ['cue'], range: [369008640, 369008641] }),
  delta: 1,
});

test('revision(): the SHA-256 of the text, as a host computes it with nothing else', async () => {
  const t = await loaded();
  assert.equal(t.revision(), sha256(proposed));
  // Pinned beside the engine's own pin (`src/edit/revision.zig`).
  assert.equal(t.revision(), '355a24949144cb0e1e82b7a24b2dbbdb34dd9a266acba81c1ec36075025c10c3');
  // Every change is a new revision, and the plan made against one names it.
  const planned = t.plan(ops.rename({ what: 'section', from: 'close', to: 'intake' }));
  assert.equal(planned.revision, t.revision());
  assert.equal(t.apply().ok, true, JSON.stringify(t.diagnostics));
  assert.notEqual(t.revision(), planned.revision);
  assert.equal(t.revision(), sha256(t.text));

  // Nothing loaded: nothing to name, and the blob says so.
  const bare = await Tempura.instantiate(wasmBytes);
  assert.equal(bare.revision(), null);
  assert.match(bare.diagnostics[0].message, /no document is loaded/);
});

test('applyTransaction: the Tide proposal renamed and reordered, the document the CLI prints', async () => {
  const t = await loaded();
  const before = t.revision();
  const applied = t.applyTransaction(TIDE);
  assert.equal(applied.status, 0, JSON.stringify(applied.diagnostics));
  assert.deepEqual(applied.diagnostics, [], 'neither step warns');

  // The CLI's `--ops` over the same proposal, and the corpus case's file.
  assert.equal(t.text, streamOf('edit-tide-transaction', 'stdout'));
  assert.equal(
    t.text,
    readFileSync(fromRepo('corpus/tide-rename-close-proposed/doc.sjon'), 'utf8'),
  );
  // The declarations read wide, chorus, intake, and every reference followed.
  const sections = [...t.text.matchAll(/^\(section :name (\w+)/gm)].map((m) => m[1]);
  assert.deepEqual(sections, ['wide', 'chorus', 'intake']);
  assert.equal(t.text.includes('close'), false);
  // …and it is a new document.
  assert.equal(t.revision(), sha256(t.text));
  assert.notEqual(t.revision(), before);
  assert.equal(t.ok, true);
});

test('applyTransaction: a refused second step changes nothing — not the text, not the revision', async () => {
  const t = await loaded();
  const before = t.revision();
  const held = t.plan(ops.rename({ what: 'section', from: 'wide', to: 'broad' }));
  assert.notEqual(held.actions, '');

  const refused = t.applyTransaction([TIDE[0], RESOLVES_NOTHING]);
  assert.equal(refused.status, 1, 'diagnostics, not success');
  assert.equal(refused.ok, false);
  // The step, then that step's own report.
  assert.match(refused.diagnostics[0].message, /^step 2 of 2 was refused/);
  assert.deepEqual(
    refused.diagnostics.slice(1).map((d) => [d.stage, d.severity, d.code]),
    [['operation', 'error', diagCode('edit_range_empty')]],
  );
  // The first step went through in memory and is nowhere.
  assert.equal(t.text, proposed);
  assert.equal(t.revision(), before);
  // …and the plan held before the transaction is spent with it.
  assert.equal(t.apply().status, 2, 'nothing is held to commit');
});

test('applyTransaction: a document a step produces that does not OPEN stops the whole thing', async () => {
  // A document that LOADS clean and does not DERIVE: the clip's repeats
  // reach past the grid ceiling. The wasm plans over whatever loaded (the
  // ruling `src/edit/host.zig` files), so the rename goes through — and
  // what comes back is what stops the transaction, with the derivation's
  // own words.
  const text = `(timeline :length 1bar)
(tempo-point :at 0q :qpm 120)
(meter-point :at 0bar :sig [4 4])

(lane :name flash
  (clip :at 0q :phrase huge :repeat 2000))

(phrase :name huge :length 9007199254740990t
  (lane :name flash))
`;
  const t = await Tempura.load(wasmBytes, text);
  assert.equal(t.ok, false, 'the load says nothing; the derivation does');
  const refused = t.applyTransaction([ops.rename({ what: 'phrase', from: 'huge', to: 'big' })]);
  assert.equal(refused.status, 1, JSON.stringify(refused.diagnostics));
  assert.match(
    refused.diagnostics[0].message,
    /^step 1 of 1 produced a document that does not open/,
  );
  assert.equal(refused.diagnostics[1].code, diagCode('tick_overflow'));
  assert.equal(t.text, text);
});

test('applyTransaction: a revision the document is not at is plan_stale, before a step is planned', async () => {
  const t = await loaded();
  const here = t.revision();
  const elsewhere = sha256('another document entirely');

  // The ask is never read: this one is not an operation, and the answer
  // is about the revision.
  const stale = t.applyTransaction([{ op: 'nonsense' }], { revision: elsewhere });
  assert.equal(stale.status, 1);
  assert.match(
    stale.diagnostics[0].message,
    /^step 1 of 1 was asked of a document at another revision/,
  );
  assert.equal(stale.diagnostics[1].code, diagCode('plan_stale'));
  assert.ok(stale.diagnostics[1].message.includes(elsewhere));
  assert.ok(stale.diagnostics[1].message.includes(here));
  assert.equal(t.text, proposed);

  // …and the revision the document IS at is no obstacle.
  const matching = t.applyTransaction(TIDE, { revision: here });
  assert.equal(matching.status, 0, JSON.stringify(matching.diagnostics));
});

test('applyTransaction: a throw is a host bug, never an answer about the document', async () => {
  const t = await loaded();
  assert.throws(() => t.applyTransaction([]), /non-empty array/);
  assert.throws(() => t.applyTransaction('not an array'), /non-empty array/);
  assert.throws(() => t.applyTransaction(TIDE, { revision: '355a…' }), /not a revision/);
  assert.equal(t.text, proposed);
});

test('undo(): puts the original back byte for byte, only while the document is what the transaction left', async () => {
  const t = await loaded();
  assert.equal(t.applyTransaction(TIDE).status, 0);

  // The document the transaction started from — the CLI's `--undo` of its
  // own record prints the same bytes.
  const undone = t.undo();
  assert.equal(undone.status, 0, JSON.stringify(undone.diagnostics));
  assert.equal(t.text, proposed);
  assert.equal(t.text, streamOf('edit-tide-transaction-undo', 'stdout'));
  assert.equal(t.revision(), sha256(proposed));

  // Again: the document is no longer the one the transaction left, and
  // the same answer says so — nothing changes.
  const again = t.undo();
  assert.equal(again.status, 1);
  assert.ok(again.diagnostics.some((d) => d.code === diagCode('plan_stale')));
  assert.equal(t.text, proposed);

  // …and after a further edit the record no longer applies either.
  const moved = await loaded();
  assert.equal(moved.applyTransaction(TIDE).status, 0);
  const committed = moved.text;
  assert.equal(moved.apply(NUDGE).ok, true, JSON.stringify(moved.diagnostics));
  const after = moved.text;
  assert.notEqual(after, committed);
  const refused = moved.undo();
  assert.equal(refused.status, 1, 'a stale undo is refused, not a bad call');
  assert.ok(
    refused.diagnostics.some((d) => d.code === diagCode('plan_stale')),
    JSON.stringify(refused.diagnostics),
  );
  assert.ok(refused.diagnostics.some((d) => d.message.includes(sha256(after))));
  assert.equal(moved.text, after, 'a refused undo changed nothing');

  // Nothing remembered at all is the one bad call.
  const bare = await loaded();
  assert.equal(bare.undo().status, 2);
});

test('the record the CLI wrote is the transaction this module remembers', async () => {
  const record = JSON.parse(
    readFileSync(fromRepo('src/cli/testdata/tide-transaction.record.json'), 'utf8'),
  );
  const t = await loaded();
  assert.equal(t.applyTransaction(TIDE).status, 0);
  assert.equal(record.before, sha256(proposed));
  assert.equal(record.after, t.revision());
  assert.equal(record.text, proposed);
  // …and undoing it restores exactly that text.
  assert.equal(t.undo().status, 0);
  assert.equal(t.text, record.text);
});

test('apply({ revision, actions }): the pair plan() handed back, refused once the document has moved', async () => {
  const retime = ops.retime({
    sel: ops.sel({ kinds: ['cue'], range: [369008640, 369008641] }),
    to: 415134720,
  });
  const planned = await loaded();
  const { actions, revision } = planned.plan(retime);
  assert.equal(revision, sha256(proposed));

  // Against the document it was made against: it commits, as the held
  // plan and the bare list do — one edit, three spellings.
  assert.equal(planned.apply().status, 0);
  const paired = await loaded();
  assert.equal(paired.apply({ revision, actions }).status, 0, JSON.stringify(paired.diagnostics));
  assert.equal(paired.text, planned.text);
  const bare = await loaded();
  assert.equal(bare.apply(actions).status, 0);
  assert.equal(bare.text, planned.text);

  // …and against a document that moved since: plan_stale, nothing written.
  const moved = await loaded();
  assert.equal(moved.apply(NUDGE).ok, true);
  const after = moved.text;
  const refused = moved.apply({ revision, actions });
  assert.equal(refused.status, 1);
  assert.equal(refused.diagnostics[0].code, diagCode('plan_stale'));
  assert.ok(refused.diagnostics[0].message.includes(revision));
  assert.ok(refused.diagnostics[0].message.includes(sha256(after)));
  assert.equal(moved.text, after);
  // A revision that is not one is a host bug.
  assert.throws(() => moved.apply({ revision: '355a…', actions }), /not a revision/);
});
