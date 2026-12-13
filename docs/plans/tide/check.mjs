import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { differences, expectAt } from './score-oracle.mjs';

const path = name => fileURLToPath(new URL(name, import.meta.url));
const read = name => readFileSync(path(name), 'utf8');
const cli = process.env.TEMPURA || path('../../../zig-out/bin/tempura');
const run = (...args) => execFileSync(cli, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] });
const points = JSON.parse(read('score-points.json'));
for (const { edit, beat, ...fields } of points.exactTicks) {
  const musicalBeat = Math.round(beat * points.musicalTicksPerBeat) / points.musicalTicksPerBeat;
  assert.deepEqual(differences(expectAt(edit, musicalBeat), fields, points.tolerance), [], edit + ' at ' + beat);
}
// Exclude the CLI banner and source path. Keep cue comments in the comparison.
const score = text => text.slice(text.indexOf('(transport ')).trim();
for (const edit of ['baseline', 'alternate', 'repeat-2', 'rename-close']) {
  const input = path('absolute/' + edit + '.sjon');
  run('validate', input);
  const output = run('export-score', input);
  assert.match(output, /\(transport /);
  assert.equal(score(output), score(read('expected/' + edit + '.score.sjon')), edit);
  console.log('PASS', edit);
}
console.log('PASS', points.exactTicks.length, 'independent musical probes agree with the reference rules');
