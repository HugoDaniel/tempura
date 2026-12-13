// The Tide score's rules, written out independently.
//
// This file is the oracle the packed score is measured against, so it reads
// no timeline, imports no generator and shares no code with the toolchain: it
// is the plan's lanes put into plain functions. Where it and the score
// disagree, one of them is wrong, and which one is a person's decision.

// ---- the score's time -----------------------------------------------------
// Two tempo points: 120 quarter notes a minute to 16b, then 166 to 52b. The
// beat is the unit every lane is written in.

export function secondsAt(beat) {
  return beat <= 16 ? beat / 2 : 8 + ((beat - 16) * 30) / 83;
}

export function beatAt(seconds) {
  return seconds <= 8 ? seconds * 2 : 16 + ((seconds - 8) * 83) / 30;
}

// ---- what an edit is ------------------------------------------------------

/** The edits the corpus carries, and how each differs from the baseline. */
export const EDITS = Object.freeze({
  baseline: { cut: 24, repeats: 3 },
  alternate: { cut: 26, repeats: 3 },
  'repeat-2': { cut: 24, repeats: 2 },
  // The same score as the baseline: a section is renamed and moved.
  'rename-close': { cut: 24, repeats: 3, sameAs: 'baseline' },
  undo: { cut: 24, repeats: 3, sameAs: 'baseline' },
});

const PHRASE = 8;
const ZOOM_FROM = 16;
const CALM_FROM = 48;
const CALM_TO = 51;

const clamp = (x, lo = 0, hi = 1) => Math.max(lo, Math.min(hi, x));
// Tempura's two named eases, as curves: in-out-sine and in-out-cubic.
export const inOutSine = (x) => (1 - Math.cos(Math.PI * clamp(x))) / 2;
export const inOutCubic = (x) => {
  const t = clamp(x);
  return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
};

/** The launches of an edit, in beats: one before the cut, then every eight
 * beats, as many times as the phrase repeats. */
export function launches(edit) {
  const { cut, repeats } = EDITS[edit];
  return Array.from({ length: repeats }, (_, index) => cut - 1 + PHRASE * index);
}

/** Which launch is the latest one at or before a beat, or null before the
 * first. */
function latestLaunch(edit, beat) {
  const due = launches(edit).filter((launch) => launch <= beat + 1e-9);
  return due.length === 0 ? null : due[due.length - 1];
}

/** The score's ten targets at a beat, with `exact` true only for a beat
 * that is itself an onset (the gate is 1 on that tick and nowhere else). */
export function expectAt(edit, beat) {
  const { cut } = EDITS[edit];
  const all = launches(edit);
  const index = all.indexOf(beat);
  const launch = latestLaunch(edit, beat);
  const age = launch === null ? -1 : beat - launch;
  return {
    stageLook: beat >= cut ? 1 : 0,
    callAge: beat - 8,
    hitAge: beat - 24,
    seaBeat: beat + 1,
    // The lane stays at 2.8: the camera's return to 1 is the shader's
    // mix(zoom, 1, pullback), not a second curve in the score.
    zoom: 1 + 1.8 * inOutSine((beat - ZOOM_FROM) / (cut - 1 - ZOOM_FROM)),
    pullback: inOutSine((beat - cut) / 4),
    formation: beat >= cut + 14.5 ? 2 : beat >= cut + 6.5 ? 1 : 0,
    calm: inOutSine((beat - CALM_FROM) / (CALM_TO - CALM_FROM)),
    recall: launch === null ? 0 : inOutCubic((age - 5) / 2),
    // [phase, launch index, exact gate, age]. Before the first launch the
    // idle lane's value stands. Within the repeats a launch's phase is its
    // age over the phrase; the last launch has no next repeat and its phase
    // is 1 from its onset, while its age keeps counting.
    jumpPacket: launch === null
      ? [0, -1, 0, -1]
      : [all.indexOf(launch) === all.length - 1 ? 1 : age / PHRASE, all.indexOf(launch), index === -1 ? 0 : 1, age],
  };
}

export const TARGETS = Object.freeze([
  'stageLook', 'callAge', 'hitAge', 'seaBeat', 'zoom', 'pullback', 'formation', 'calm', 'recall', 'jumpPacket',
]);

// Values that must be exact: a choice is a choice.
const DISCRETE = new Set(['stageLook', 'formation', 'jumpPacket[1]', 'jumpPacket[2]']);

/** Every difference between what the score wrote and what the rules say,
 * as one entry per component over `tolerance` (or any difference at all for
 * a discrete one). */
export function differences(actual, expected, tolerance) {
  const found = [];
  for (const name of Object.keys(expected)) {
    const want = expected[name];
    const got = actual[name];
    const components = Array.isArray(want) ? want : [want];
    components.forEach((value, component) => {
      const key = Array.isArray(want) ? `${name}[${component}]` : name;
      const theirs = Array.isArray(want) ? (Array.isArray(got) ? got[component] : undefined) : got;
      const label = Array.isArray(want) && !Array.isArray(got) ? `${name} (not a vector)` : key;
      if (typeof theirs !== 'number' || !Number.isFinite(theirs)) {
        found.push({ target: label, expected: value, actual: theirs, error: Infinity });
        return;
      }
      const error = Math.abs(theirs - value);
      if (error > tolerance || (DISCRETE.has(key) && error > 0)) {
        found.push({ target: label, expected: value, actual: theirs, error });
      }
    });
  }
  return found;
}
