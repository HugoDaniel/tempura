// What every proof here drives: tempura's wasm, the real pacer driver and
// the identity of that driver. accept.mjs loads the same kit; this module is
// the spelling a second proof (age-proof.mjs) imports, so two proofs cannot
// disagree about which wasm answered.

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';

/** A path under this directory, as `import.meta.url` resolves it. */
export const path = (name) => new URL(name, import.meta.url);
/** A path under the Tempura root. */
export const repo = (name) => new URL(`../../../${name}`, import.meta.url);

/** One CLI call. Its exit code is the document's verdict, so the code is
 * returned rather than thrown. */
export function ask(cli, ...args) {
  const run = spawnSync(cli, args, { stdio: ['ignore', 'pipe', 'pipe'] });
  if (run.error) throw run.error;
  return { status: run.status, signal: run.signal, out: run.stdout, err: text(run.stderr) };
}

const text = (buffer) => buffer.toString('utf8');

/** tempura's wasm, the real pacer driver, and the identity of its wasm. */
export async function loadKit() {
  const pkg = path('../../../npm/tempura/package.json');
  let pacer;
  try {
    const require = createRequire(pkg);
    const wasmPath = require.resolve('pacer/pacer.wasm');
    const bytes = readFileSync(wasmPath);
    pacer = {
      Pacer: (await import(pathToFileURL(require.resolve('pacer')).href)).Pacer,
      wasm: new WebAssembly.Module(bytes),
      sha256: createHash('sha256').update(bytes).digest('hex'),
      wasmPath,
    };
  } catch (error) {
    assert.fail(
      `pacer does not resolve from ${pkg.pathname}, so no folded value can be checked: ${error.message}`,
    );
  }
  return { ...pacer, tempuraWasm: new WebAssembly.Module(readFileSync(repo('npm/tempura/tempura.wasm'))) };
}

/** Every write of one tick, folded by name with last-writer-wins. The
 * driver returns EVERY write of a tick — an idle track's and a trigger's —
 * and a target's value is its LAST writer. */
export function foldAt(driver, tick) {
  const writes = driver.evalTicks(tick);
  if (writes === null) return null;
  const folded = {};
  for (const write of writes) {
    folded[write.name] =
      write.ncomp === 1 ? write.value[0] : Array.from(write.value.slice(0, write.ncomp));
  }
  return folded;
}

/** The IEEE-754 bits of a float32: what a "bit for bit" claim is made on,
 * since the driver answers Float32 lanes. */
export const bits = (x) => new Uint32Array(new Float32Array([x]).buffer)[0];

/** Whether two folded writes carry the same bits, target by target and
 * component by component. A target one of them lacks is a difference. */
export function sameBits(x, y) {
  const names = Object.keys(x).sort();
  if (names.join('|') !== Object.keys(y).sort().join('|')) return false;
  return names.every((name) => {
    const a = Array.isArray(x[name]) ? x[name] : [x[name]];
    const b = Array.isArray(y[name]) ? y[name] : [y[name]];
    return a.length === b.length && a.every((v, i) => bits(v) === bits(b[i]));
  });
}

/** The score `tempura.wasm` prints for a document's text, driven the way the
 * npm glue drives it: instantiate, reload from the text, export. */
export async function wasmScore(kit, text) {
  const { Tempura } = await import(pathToFileURL(repo('npm/tempura/src/index.js').pathname).href);
  const t = await Tempura.instantiate(kit.tempuraWasm);
  t.reload(text);
  const score = t.exportScore();
  if (score === null) {
    assert.fail(`tempura.wasm refuses to export: ${JSON.stringify(t.diagnostics)}`);
  }
  return score;
}
