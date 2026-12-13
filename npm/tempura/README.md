# @mr_hugo/tempura

JS glue for **tempura.wasm** — the timeline as a value: one
[SJON](https://git.hugodaniel.com/hugo/SJON) document, `(timeline …)`, as the
authoritative arrangement of a piece in musical time, with the `.mid` and `.it`
cores that read and write those files as values.

tempura is a pure function from documents and files to values, text and bytes.
It never reads a clock, never owns a loop and never plays anything: it does not
evaluate a value at time `t` — it produces the [pacer](https://git.hugodaniel.com/hugo/pacer)
score that does. Same input ⇒ byte-identical output, in the browser and natively.

ESM-only. Ships JavaScript source + generated `.d.ts` types + `tempura.wasm`.

Source and issues: <https://github.com/HugoDaniel/tempura>.

## Install

Publish and install the scoped package from npm:

```sh
npm install @mr_hugo/tempura
```

## You supply the wasm bytes

The package ships `tempura.wasm`, but nothing here fetches it for you — you pass
the bytes (or a compiled `WebAssembly.Module`) to `Tempura.load`. Resolve the
shipped binary via the `@mr_hugo/tempura/tempura.wasm` subpath:

```js
// Browser (bundler) — import the asset URL, then fetch it. Use your
// bundler's URL suffix/loader: Vite/webpack `?url`, esbuild `file`, …
import wasmUrl from '@mr_hugo/tempura/tempura.wasm?url';
const wasm = await fetch(wasmUrl).then((r) => r.arrayBuffer());
```

```js
// Node
import { readFileSync } from 'node:fs';
const wasm = readFileSync(new URL(import.meta.resolve('@mr_hugo/tempura/tempura.wasm')));
```

## A document in, answers out

```js
import { Tempura } from '@mr_hugo/tempura';

const t = await Tempura.load(wasm, documentText);
if (!t.ok) console.warn(t.diagnostics); // spans into the document's own text

t.timeline(); // tempo segments, meters, sections, cues, the lane index
t.at(12.5); // where a clock lands: tick, bar, beat, the cues either side
t.atTick(184504320n); // the same answer, asked on the grid
t.snap(1000n, 'q16'); // the nearest grid line under the meter in force
t.exportScore(); // the pacer score this arrangement conducts
t.exportScoreMap(); // each emitted position: its score span and the document node it came from
t.exportScoreOrigins(); // the companion: what each span is, what placed it, every origin
t.build('mid'); // the document as a file, residue attached
```

Ticks are `BigInt`: the grid is `i64` on TPQ = 46 126 080 per quarter note, and
a bar of a long piece leaves a double's exact range.

## A file in, a document out

```js
const t = await Tempura.load(wasm, midiBytes, { kind: 'mid' });
t.text; // the file as a (timeline …) document — the dump ran in the wasm
```

There is **no filesystem** in wasm, so a document whose `(anchor …)` names a
file it cannot read says `anchor_unavailable` and stays loaded; hand the bytes
over and it reloads with every offset resolved:

```js
const t = await Tempura.load(wasm, savedDocumentText);
t.attachAnchor(theFileItNames); // checked against :size and :sha256
```

A saved document plus its file always reopens and rebuilds — that round trip is
gated in this package's tests, both kinds, against the native build.

## Editing

```js
import * as ops from '@mr_hugo/tempura/ops';

const { actions } = t.plan(ops.retime({ sel: ops.sel({ kinds: ['note'] }), delta: 46126080 }));
// `actions` is the plan as SJON edit actions — show it, diff it, edit it
t.apply(); // commit the plan just shown
t.apply(actions); // …or a list a host has struck lines out of
t.apply(ops.transpose({ sel: ops.sel({ keys: [36] }), semitones: 12 })); // …or plan and commit in one call
t.text; // the edited document, its layout preserved
```

A plan the engine refused is the empty action list `[]` with the reason in
`diagnostics`, and it never reaches the document.

Several operations are one transaction, all of them or none: each is planned
over the document the one before it produced, and the document is written
only if every step's opens clean. A document's `revision()` is the SHA-256 of
its text, so a host can tell when the document has moved under a plan.

```js
const before = t.revision();
t.applyTransaction(
  [ops.rename({ what: 'section', from: 'close', to: 'intake' }), ops.reorder({ name: 'intake', after: 'chorus' })],
  { revision: before }, // …only while the document is still at that revision
);
t.undo(); // one step back, only while the document is what the transaction left
```

`applyTransaction()` and `undo()` answer what `apply()` answers: `ok` is false
and `diagnostics` says why when a step was refused or the document has moved
on. `plan()` reports the `revision` its actions were made against, and
`apply({ revision, actions })` commits that pair on that document alone.

## The blobs

`@mr_hugo/tempura/blobs` exports the five decoders for a host that drives the `tpr_*`
exports itself through `t.exports`: `decodeTimeline` (`'TPTL'`),
`decodePlayhead` (`'TPPH'`), `decodeMap` (`'TPMP'`), `decodeOrigins`
(`'TPOR'`) and `decodeDiagnostics` (`'TPDG'`). They mirror
`src/TprAbi.zig`, which is the format's definition.

The map is the source-map seam: `t.exportScoreMap()` answers one record per
emitted position with a `text` span into the score and the `doc` span (or
spans, when the export merged onsets or tempo points) it came from. Hand a
`doc` span to SJON's `sjon_address_of_span` over the document text and the
edit engine has an address to land on; call `exportScore()` and
`exportScoreMap()` with the same options, because both run the same export.

The companion says what the map's spans *are*: `t.exportScoreOrigins()`
answers one write per mapped position that has something to say — its
`entry` indexes the map's records — with each contributing span's `role`
(and, on the four relation roles, the `edge` it lands on), and for a placed
write the `(place …)`, `(bind …)`, phrase child and repeat that put it
there. It also answers every formula lane origin the export lowered, with
the tick each end landed on and the form that declares its landmark. The
map and the companion share wasm's map zone, so read (or copy) the map
first, then ask for the origins with the same options.

## Licence

CC0-1.0.
