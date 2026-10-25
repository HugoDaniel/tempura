# tempura — the timeline as a value

The family's timeline core: a versatile timeline with no UI. One SJON
document, `(timeline …)`, is the authoritative arrangement of a piece in
musical time — tempo and meter maps, sections and cues, lanes of notes
and keyframes, pattern queries and formulas, phrases placed as clips,
pacer's controls passed through.

One tick grid contains SJON's and pacer's grid, every DAW's SMF division
and Impulse Tracker's tick exactly. A `.mid` and a `.it` are read as
values, 1:1 with the bytes, and written back deterministically. What the
timeline says and the file cannot rides in that file's own metadata
slots, so the file alone reconstructs the document while a DAW or a
tracker still opens it as if nothing were there.

tempura never evaluates a value at time `t`. It exports the pacer score
that does.

Source and releases: <https://github.com/HugoDaniel/tempura>.

Zig 0.16, CC0-1.0, no runtime dependency but SJON (pinned to the
published 1.5.0 release archive, fetched by Zig; no sibling checkout
needed). Same inputs give byte-identical outputs, native and wasm32.

```
tools/zt cli
zig-out/bin/tempura build examples/tracker/piece.sjon --kind it -o piece.it
zig-out/bin/tempura dump piece.it            # the document comes back
zig-out/bin/tempura check-residue piece.it   # and here is why it could
```

## Install

- **npm** (self-hosted registry):
  `npm install tempura --registry=https://git.hugodaniel.com/api/packages/hugo/npm/`
  — see `npm/tempura/README.md` for the wasm-bytes handoff.
- **Zig**: declare the package and import the `tempura` module; SJON 1.5.0 is
  fetched from the pinned archive. Zig 0.16.0 or newer.
- **CLI**: `tools/zt cli` builds `zig-out/bin/tempura`.

Release notes are in `CHANGELOG.md`.

## The verbs

`tempura <verb> FILE`. `-` reads stdin, artifacts go to stdout unless
`-o` names a file, diagnostics always go to stderr. `zig-out/bin/tempura
--help` is the full option list.

| Verb | What it answers |
|---|---|
| `dump FILE` | a `.mid` or `.it` as a timeline document |
| `build DOC --kind K` | a document as a `.mid` or `.it`, residue attached (`-o`'s extension or a lone anchor can say `K` instead) |
| `export DOC --kind K` | the same file with no residue, for playing |
| `validate DOC` | the schema and host checks, with spans |
| `inspect FILE` | the annotated byte map of a `.mid` or `.it` |
| `timeline DOC` | the derived `TimeMap` as data (`--json` too) |
| `export-score DOC` | the pacer score |
| `inline DOC` | an anchor's tiers, dumped into the document |
| `edit DOC --op JSON` | plan and apply one structural edit |
| `at DOC --seconds S` | one playhead answer, decoded |
| `check-residue FILE` | what a file carries, and whether it still agrees |

Exit codes are a verdict on the input, not on the tool: `0` no errors,
`1` the document or file has errors, `2` a usage error, `3` out of
memory or a dead output stream.

## The build verbs

**Every build goes through `tools/zt`**, never `zig build` directly. It
is a `mkdir` lock that serialises compilation machine-wide and caps the
job count, because several parallel Debug test builds will exhaust this
machine's memory. If it prints `waiting`, wait.

| Command | Purpose |
|---|---|
| `tools/zt test` | every inline test; `-Dtest-root=<path-relative-to-src>` runs one subtree |
| `tools/zt verify` | the gate: test + CLI goldens + native corpus + `node --test` + the wasm size budget + the pacer-schema drift check + the generated-docs drift check |
| `tools/zt corpus` | the native golden gate; `-- --update` regenerates and the diff is reviewed |
| `tools/zt fixtures` | re-derive the corpus's committed binary fixtures from the cores' builders |
| `tools/zt landing` | regenerate `npm/tempura/test/fixtures` for the pacer landing proof |
| `tools/zt cli` | the native `tempura` binary, into `zig-out/bin/` |
| `tools/zt run -- <args>` | the same binary, run without installing it |
| `tools/zt wasm` | `tempura.wasm`, wasm32-freestanding, ReleaseSmall, and a copy into `npm/tempura/` |
| `tools/zt wasm-budget` | the wasm against its frozen size ceiling |
| `tools/zt fuzz` | the never-panic harnesses, separate from `verify` so the gate stays fast |
| `tools/zt conform` | the oracle matrix (libopenmpt, midicsv, the OpenMPT wiki cases); skips with a reason and exits 0 when a tool is absent, and is a nightly job rather than part of `verify` |
| `tools/zt audit-diagnostics` | every raised `Diag.Code` variant is referenced by name in some test |
| `tools/zt docs` | regenerate `docs/timeline-language.md` from `schema/tempura.sjon`'s own descriptions |
| `tools/zt cli-golden` | regenerate the CLI goldens |

## The fidelity ladder, as shipped

| Rung | Claim | Where it is asserted |
|---|---|---|
| 1 | `write(read(bytes)) == bytes` for every file the canonical writers produced | the corpus's `(roundtrip)` and `(build)` directives, both formats |
| 2 | `read(write(read(f))) ≡ read(f)` for a foreign layout — event by event for a `.mid`, field by field with every pass-through region byte-equal for a `.it` | the corpus's `(roundtrip)`, over fixtures the canonical writer would never have produced |
| 3 | `dump(build(doc, kind))` is the document again at the timeline tier | the corpus's `(build)` directive, `(rung3 :ok …)` per case |
| — | music-exact under a foreign edit: a changed lane's hash stops matching, the file's events become the truth for what the file can say, and the diagnostics list the loss | the seven `residue-*` corpus cases and `demos/e3-one-file/` |
| — | never-panic over arbitrary bytes: both readers, the VLQ decoder, the pattern unpacker, the residue unpackers, the pattern queries and `dump` | `tools/zt fuzz` (`src/fuzz.zig`) |
| — | one answer, two hosts: the golden corpus re-derived from `tempura.wasm` in `node` | `npm/tempura/test/corpus.test.js`, inside `verify` |
| — | every printed position lands on the tick tempura claims, read back by the real `pacer.wasm` | `npm/tempura/test/landing.test.js`, with a mutation test that fails on a one-tick error |

87 corpus cases, and every shipped example is one of them.

## What is unmeasured

These claims are stated and NOT fully verified, and none of them is assumed
green anywhere in this repo.

1. **Residue survival per tool.** Whether OpenMPT, Schism, IT 2.14 or any
   DAW keeps the payloads through a re-save or a re-export. libopenmpt and
   Schism Tracker have measured loads and playback, but no re-save result;
   Impulse Tracker 2.14 and the DAWs are unrun. The procedure and the tables
   are `conformance/CHECKLIST.md` section C. The design is total either way: a
   file whose residue is gone dumps as a derived skeleton.
2. **Invisibility to foreign readers.** The libopenmpt half now runs over the
   corpus (`tools/zt conform`); the DAW half is manual and unrun. The
   `midicsv` round trip refuses the SMPTE fixture, an oracle limitation named
   in section C and `CHANGELOG.md`.
3. **The impulsos measure.** E0's census of a real piece's beat-level
   facts. The piece is not on this machine, so no count was estimated and
   no conclusion drawn from it.

`docs/plans/04-residue.md`'s progress log carries the same list with its
date.

`docs/plans/04-residue.md`'s progress log carries the same list with its
date.

## Where things are

| Path | What |
|---|---|
| `docs/plans/` | the spec, `00`–`11`; read `README.md` there first and `11-demos-and-milestones.md` when picking up work |
| `docs/plans/11-demos-and-milestones.md` | the status board and the **ledger of decisions** — every ruling, dated, with what it would cost if wrong |
| `docs/timeline-language.md` | the timeline vocabulary, generated from the manifest and drift-gated |
| `docs/residue.md` | the payload formats, restated so another reader could implement them |
| `docs/grid.md` | the tick grid and its tables, restated for consumers |
| `CLAUDE.md` | the conventions: layering, aggregators, the frozen surfaces, the gates |
| `schema/` | four manifests plus the harness one; `pacer.sjon` is a verbatim copy and drift-gated |
| `examples/` | a native piece, a DAW piece, a tracker piece, each a corpus case |
| `demos/` | one directory per milestone, with the commands that produced it |
| `conformance/` | the oracle matrix, the manual checklist, the version pins |
| `npm/tempura/` | the ESM glue around `tempura.wasm`, and the parity and landing tests |

The 0.1.0 tag `v0.1.0` is pushed to
`https://github.com/HugoDaniel/tempura` at commit `4a9d4fc`. npm publication
and the manual residue/DAW gates remain pending. The code reaches E3 with its
freezes documented.
