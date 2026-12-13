// A reader for pacer score text, and the comparison two scores take.
//
// The acceptance compares an export with its twin by what the two say:
// where each writer sits on pacer's tick grid, in which order, with which
// easing. It cannot compare bytes, because the spelling is allowed to
// move. Cue comments come and go, the header prints a lane count, and an
// equivalent expression may be written another way. So this reads the
// score as SJON (forms, `:key value` pairs, `[...]` vectors, numbers
// with a unit such as `6bar` or `30.5b`, `;` comments) into one record
// per writer and compares the two lists of records.
//
// Nothing here comes from the exporter. A reader built on the exporter's
// own structures would agree with it by construction.

// pacer's ticks per bar. A bar is that many ticks whatever the meter is,
// and a beat under `[n d]` is PPC / n of them, exact for every n in
// pacer's meter bound of 1..16.
const PPC = 720720;

// Expressions that may be spelled two ways and mean one thing: one row
// per equivalence, `[one spelling, the other]`, each a token stream. Both
// sides of an `:expr` comparison are reduced through this table first, so
// the order inside a row does not matter. A row is matched against a
// whole `:expr`, never a part of one.
//
// It starts empty on purpose. A row is a claim that two spellings have
// one value at every beat, and that is a person's call to make. The brief
// lowers `(since (start chorus))` to `(- beat 24)` in this meter, so if
// the export prints the first where the twin has the second, the row to
// add, once someone has confirmed the two agree, is
//
//   [['(', 'since', '(', 'start', 'chorus', ')', ')'], ['(', '-', 'beat', '24', ')']]
const EXPRESSIONS = [];

const DELIMITER = ' \t\r\n,()[]";';

/** The score's tokens: `(`, `)`, `[`, `]`, `:key` without its colon, and
 * atoms. A comment runs to the end of its line and is dropped, so cue
 * comments and the header never reach a comparison. */
function tokenize(text) {
  const out = [];
  let line = 1;
  let i = 0;
  while (i < text.length) {
    const c = text[i];
    if (c === '\n') {
      line += 1;
      i += 1;
    } else if (c === ';') {
      while (i < text.length && text[i] !== '\n') i += 1;
    } else if (' \t\r,'.includes(c)) {
      i += 1;
    } else if ('()[]'.includes(c)) {
      out.push({ kind: c, text: c, line });
      i += 1;
    } else if (c === '"') {
      let j = i + 1;
      let body = '';
      while (j < text.length && text[j] !== '"') {
        if (text[j] === '\\' && j + 1 < text.length) {
          body += text.slice(j, j + 2);
          j += 2;
          continue;
        }
        if (text[j] === '\n') line += 1;
        body += text[j];
        j += 1;
      }
      if (j >= text.length) {
        throw new SyntaxError(`score text: a string opens on line ${line} and never closes`);
      }
      out.push({ kind: 'str', text: body, line });
      i = j + 1;
    } else {
      let j = i;
      while (j < text.length && !DELIMITER.includes(text[j])) j += 1;
      const word = text.slice(i, j);
      const kind = atomKind(word);
      out.push({ kind, text: word.startsWith(':') ? word.slice(1) : word, line });
      i = j;
    }
  }
  return out;
}

function atomKind(word) {
  if (word.startsWith(':')) return 'key';
  if (/^[-+]?(\d|\.\d)/.test(word)) return 'num';
  return word === 'true' || word === 'false' ? 'bool' : 'sym';
}

/**
 * One value from `tokens` at `at`: the node, and the index after it.
 * A node is a form (`head`, `items`), a vector (`items`), an atom
 * (`kind`, `text`) or, inside a form's `items`, a `:key value` pair.
 * @param {ReturnType<typeof tokenize>} tokens
 * @param {number} at
 * @returns {[object, number]}
 */
function readValue(tokens, at) {
  const tok = tokens[at];
  if (!tok) throw new SyntaxError('score text: it ends in the middle of a value');
  if (tok.kind === '(' || tok.kind === '[') {
    const form = tok.kind === '(';
    const head = tokens[at + 1];
    if (form && (!head || head.kind !== 'sym')) {
      throw new SyntaxError(`score text: line ${tok.line}: a form opens with its head`);
    }
    const node = {
      t: form ? 'form' : 'vec',
      head: form ? head.text : null,
      items: [],
      line: tok.line,
    };
    let i = at + (form ? 2 : 1);
    for (;;) {
      const here = tokens[i];
      if (!here) {
        throw new SyntaxError(`score text: line ${tok.line}: the ${tok.kind} never closes`);
      }
      if (here.kind === (form ? ')' : ']')) return [node, i + 1];
      if (form && here.kind === 'key') {
        const [value, next] = readValue(tokens, i + 1);
        node.items.push({ t: 'kv', key: here.text, value });
        i = next;
        continue;
      }
      const [value, next] = readValue(tokens, i);
      node.items.push(value);
      i = next;
    }
  }
  if (tok.kind === ')' || tok.kind === ']') {
    throw new SyntaxError(`score text: line ${tok.line}: a value is missing before ${tok.kind}`);
  }
  return [{ t: 'atom', kind: tok.kind, text: tok.text, line: tok.line }, at + 1];
}

/** The score's top-level forms, in the order the text prints them. */
function rootsOf(text) {
  const tokens = tokenize(text);
  const roots = [];
  let i = 0;
  while (i < tokens.length) {
    const [node, next] = readValue(tokens, i);
    i = next;
    if (node.t === 'form') roots.push(node);
  }
  return roots;
}

/** A value as a token stream: what a `:expr`, a `:pattern` or an easing
 * form says once its whitespace is gone. A `:key` inside a form keeps its
 * colon, so a key never reads as a value. */
function tokensOf(node) {
  if (node.t === 'form') {
    const items = node.items.map((item) =>
      item.t === 'kv' ? [`:${item.key}`, ...tokensOf(item.value)] : tokensOf(item),
    );
    return ['(', node.head, ...items.flat(), ')'];
  }
  if (node.t === 'vec') return ['[', ...node.items.flatMap(tokensOf), ']'];
  return [node.text];
}

/** The form's `:key` value, or null when it carries no such key. */
function keyed(form, key) {
  const pair = form.items.find((item) => item.t === 'kv' && item.key === key);
  return pair ? pair.value : null;
}

/** What a form says beyond the keys read by name and the positional
 * children `consumed` claims: every other `:key` with its value as a
 * token stream, and every other positional child under a null key.
 * Kept so that nothing a form says goes without a comparison. */
function extrasOf(form, keys, consumed = () => false) {
  return form.items
    .filter((item) => (item.t === 'kv' ? !keys.includes(item.key) : !consumed(item)))
    .map((item) => (item.t === 'kv' ? [item.key, tokensOf(item.value)] : [null, tokensOf(item)]));
}

/** What a node says when it names something. */
function nameOf(node) {
  if (node === null) return null;
  return node.t === 'atom' ? node.text : tokensOf(node).join(' ');
}

function number(node) {
  return node !== null && node.t === 'atom' && node.kind === 'num' ? Number(node.text) : null;
}

/** A key's `:value`: a number, a vector of numbers, or what it says. */
function valueOf(node) {
  const only = number(node);
  if (only !== null) return only;
  if (node === null) return null;
  return node.t === 'vec' ? node.items.map(valueOf) : tokensOf(node).join(' ');
}

/**
 * pacer's reading of a position literal: one multiply, one floor. A bar
 * is PPC ticks whatever the meter is; a beat is `tpb` of them. A literal
 * that cannot be placed on the tick grid comes back with `tick: null`
 * and the reason in `why`.
 */
function positionOf(node, tpb) {
  const text = nameOf(node);
  const match = /^([-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?)(bar|b|s)?$/.exec(text ?? '');
  if (!match) return { text, tick: null, why: 'it is not a number with a unit' };
  if (match[2] === 'bar') return { text, tick: Math.floor(Number(match[1]) * PPC) };
  if (match[2] === 'b') return { text, tick: Math.floor(Number(match[1]) * tpb) };
  const why =
    match[2] === 's'
      ? 'it is in seconds, which only the tempo map can place on the tick grid'
      : 'it has no unit';
  return { text, tick: null, why };
}

const isKeyForm = (item) => item.t === 'form' && item.head === 'key';

/** What writes a track: its keys, or the one source it names. */
function sourceOf(keyForms, expr, pattern) {
  if (keyForms.length > 0) return 'keys';
  if (expr !== null) return 'expr';
  return pattern !== null ? 'pattern' : 'none';
}

/**
 * A score as one record per writer.
 *
 * `transport` is `{ bpm, meter, dur, end, extra }`; `tempos`, `scenes`,
 * `tracks`, `triggers` and `others` are lists in the order the text
 * prints them, each record carrying in `who` what it writes or is named.
 * A track's `source` is `keys`, `expr`, `pattern` or `none`. `order`
 * lists every root in text order as `{ kind, who }`, which is how two
 * writers of one target are seen to change places.
 *
 * @param {string} text
 */
export function readScore(text) {
  const roots = rootsOf(text);
  const transportRoot = roots.find((root) => root.head === 'transport') ?? null;
  const meterNode = transportRoot ? keyed(transportRoot, 'meter') : null;
  const meter =
    meterNode?.t === 'vec' ? meterNode.items.map((item) => number(item) ?? Number.NaN) : null;
  const n = meter?.[0];
  // Without a meter the numerator is missing or outside pacer's bound of
  // 1..16, and a beat is read as [4 4]'s: the meter the export substitutes
  // for one pacer cannot carry.
  const beatsPerBar = Number.isInteger(n) && n >= 1 && n <= 16 ? n : 4;
  const tpb = PPC / beatsPerBar;

  const position = (node) => (node === null ? null : positionOf(node, tpb));
  const score = {
    meter: meter ?? [beatsPerBar, 4],
    tpb,
    transports: 0,
    transport: null,
    tempos: [],
    scenes: [],
    tracks: [],
    triggers: [],
    others: [],
    order: [],
  };

  for (const root of roots) {
    const target = nameOf(keyed(root, 'target'));
    if (root.head === 'transport') {
      score.transports += 1;
      if (score.transport === null) {
        score.transport = {
          bpm: number(keyed(root, 'bpm')),
          meter: meterNode ? tokensOf(meterNode) : null,
          dur: position(keyed(root, 'dur')),
          end: nameOf(keyed(root, 'end')),
          extra: extrasOf(root, ['bpm', 'meter', 'dur', 'end']),
        };
      }
      score.order.push({ kind: 'transport', who: null });
    } else if (root.head === 'tempo') {
      score.tempos.push({
        who: null,
        at: position(keyed(root, 'at')),
        bpm: number(keyed(root, 'bpm')),
        extra: extrasOf(root, ['at', 'bpm']),
      });
      score.order.push({ kind: 'tempo', who: null });
    } else if (root.head === 'scene') {
      const name = nameOf(keyed(root, 'name'));
      score.scenes.push({
        who: name,
        at: position(keyed(root, 'at')),
        dur: position(keyed(root, 'dur')),
        extra: extrasOf(root, ['name', 'at', 'dur']),
      });
      score.order.push({ kind: 'scene', who: name });
    } else if (root.head === 'track') {
      const keyForms = root.items.filter(isKeyForm);
      const expr = keyed(root, 'expr');
      const pattern = keyed(root, 'pattern');
      const source = sourceOf(keyForms, expr, pattern);
      const keys = keyForms.map((form) => {
        const ease = keyed(form, 'ease');
        return {
          at: position(keyed(form, 'at')),
          value: valueOf(keyed(form, 'value')),
          ease: ease === null ? null : tokensOf(ease),
          extra: extrasOf(form, ['at', 'value', 'ease']),
        };
      });
      score.tracks.push({
        who: target,
        source,
        // What an `:expr` or a `:pattern` says, kept as it was spelled.
        tokens: source === 'keys' ? [] : tokensOf(expr ?? pattern),
        keys,
        extra: extrasOf(root, ['target', 'expr', 'pattern'], isKeyForm),
      });
      score.order.push({ kind: 'track', who: target });
    } else if (root.head === 'trigger') {
      const at = keyed(root, 'at');
      score.triggers.push({
        who: target,
        at: (at?.t === 'vec' ? at.items : at ? [at] : []).map(position),
        extra: extrasOf(root, ['target', 'at']),
      });
      score.order.push({ kind: 'trigger', who: target });
    } else {
      score.others.push({ who: root.head, tokens: tokensOf(root) });
      score.order.push({ kind: root.head, who: root.head });
    }
  }
  return score;
}

// Comparing two scores

const sameList = (x, y) => x.length === y.length && x.every((item, i) => item === y[i]);

function sameValue(x, y) {
  if (Array.isArray(x) || Array.isArray(y)) {
    const both = Array.isArray(x) && Array.isArray(y);
    return both && x.length === y.length && x.every((item, i) => sameValue(item, y[i]));
  }
  return x === y || (Number.isNaN(x) && Number.isNaN(y));
}

/** Two positions agree when they land on one pacer tick. Two that cannot
 * be placed agree only when they are spelled alike. */
function samePosition(x, y) {
  if (x === null || y === null) return x === y;
  if (x.tick === null || y.tick === null) return x.tick === y.tick && x.text === y.text;
  return x.tick === y.tick;
}

const showPosition = (p) => {
  if (p === null) return 'nothing';
  if (p.tick === null) return `${p.text} (not on the tick grid: ${p.why})`;
  return `${p.text} (${p.tick} ticks)`;
};
const showValue = (v) => (Array.isArray(v) ? `[${v.map(showValue).join(' ')}]` : String(v));
const showTokens = (t) => (t === null ? 'nothing' : t.join(' '));
const showNames = (list) => (list.length === 0 ? 'none' : list.join(', '));

/** An `:expr` with the substitution table applied. */
function expressionOf(tokens) {
  const said = tokens.join(' ');
  for (const [one, other] of EXPRESSIONS) {
    if (said === other.join(' ')) return one;
  }
  return tokens;
}

/**
 * Every difference between an export and its twin, as one line each.
 * An empty list means the two are equivalent: the same writers, in the
 * same order, at the same pacer ticks, with the same values and easing.
 * Each line names the writer kind, its index and both values.
 *
 * @param {string} text the export
 * @param {string} twinText the absolute score it must be equivalent to
 * @returns {string[]}
 */
export function compareScores(text, twinText) {
  const a = readScore(text);
  const b = readScore(twinText);
  /** @type {string[]} */
  const found = [];

  const differs = (label, field, x, y, show = String, same = (p, q) => p === q) => {
    if (!same(x, y)) {
      found.push(`${label}: ${field} is ${show(x)} in the export but ${show(y)} in the twin`);
    }
  };
  const extras = (label, x, y) => {
    const name = (key) => (key === null ? 'a positional child' : `:${key}`);
    for (const [key, tokens] of x) {
      const other = y.find(([otherKey]) => otherKey === key);
      if (!other) {
        found.push(
          `${label}: the export carries ${name(key)} ${tokens.join(' ')} and the twin does not`,
        );
      } else {
        differs(label, name(key), tokens, other[1], showTokens, sameList);
      }
    }
    for (const [key] of y) {
      if (!x.some(([own]) => own === key)) {
        found.push(`${label}: the twin carries ${name(key)} and the export does not`);
      }
    }
  };

  // One list of records against the other, index by index.
  const lists = (kind, x, y, one) => {
    if (x.length !== y.length) {
      const only = (mine, theirs) =>
        mine.map((r) => r.who).filter((who) => !theirs.some((r) => r.who === who));
      found.push(
        `${kind}s: the export has ${x.length}, the twin ${y.length}. ` +
          `Only the export has: ${showNames(only(x, y))}. ` +
          `Only the twin has: ${showNames(only(y, x))}`,
      );
    }
    for (let i = 0; i < Math.min(x.length, y.length); i += 1) {
      one(`${kind} #${i}${x[i].who === null ? '' : ` (${x[i].who})`}`, x[i], y[i]);
    }
  };

  if (a.transports !== b.transports) {
    found.push(
      `transport: the export has ${a.transports} (transport ...) forms, the twin ${b.transports}`,
    );
  }
  if (a.transport !== null && b.transport !== null) {
    const label = 'transport #0';
    differs(label, ':bpm', a.transport.bpm, b.transport.bpm);
    differs(label, ':meter', a.transport.meter, b.transport.meter, showTokens, sameList);
    differs(label, ':dur', a.transport.dur, b.transport.dur, showPosition, samePosition);
    differs(label, ':end', a.transport.end, b.transport.end);
    extras(label, a.transport.extra, b.transport.extra);
  }

  lists('tempo', a.tempos, b.tempos, (label, x, y) => {
    differs(label, ':at', x.at, y.at, showPosition, samePosition);
    differs(label, ':bpm', x.bpm, y.bpm);
    extras(label, x.extra, y.extra);
  });

  lists('scene', a.scenes, b.scenes, (label, x, y) => {
    differs(label, ':name', x.who, y.who);
    differs(label, ':at', x.at, y.at, showPosition, samePosition);
    differs(label, ':dur', x.dur, y.dur, showPosition, samePosition);
    extras(label, x.extra, y.extra);
  });

  lists('track', a.tracks, b.tracks, (label, x, y) => {
    if (x.source !== y.source) {
      found.push(`${label}: its source is ${x.source} in the export but ${y.source} in the twin`);
      return;
    }
    if (x.source === 'keys') {
      if (x.keys.length !== y.keys.length) {
        found.push(`${label}: the export has ${x.keys.length} keys, the twin ${y.keys.length}`);
      }
      for (let i = 0; i < Math.min(x.keys.length, y.keys.length); i += 1) {
        const key = `${label} key #${i}`;
        differs(key, ':at', x.keys[i].at, y.keys[i].at, showPosition, samePosition);
        differs(key, ':value', x.keys[i].value, y.keys[i].value, showValue, sameValue);
        differs(key, ':ease', x.keys[i].ease, y.keys[i].ease, showTokens, sameList);
        extras(key, x.keys[i].extra, y.keys[i].extra);
      }
    } else {
      // An `:expr` goes through the substitution table before it is read.
      const said = x.source === 'expr';
      const same = said ? (p, q) => sameList(expressionOf(p), expressionOf(q)) : sameList;
      differs(label, said ? ':expr' : ':pattern', x.tokens, y.tokens, showTokens, same);
    }
    extras(label, x.extra, y.extra);
  });

  lists('trigger', a.triggers, b.triggers, (label, x, y) => {
    if (x.at.length !== y.at.length) {
      found.push(`${label}: the export has ${x.at.length} onsets, the twin ${y.at.length}`);
    }
    for (let i = 0; i < Math.min(x.at.length, y.at.length); i += 1) {
      differs(label, `onset #${i}`, x.at[i], y.at[i], showPosition, samePosition);
    }
    extras(label, x.extra, y.extra);
  });

  lists('root', a.others, b.others, (label, x, y) => {
    if (x.who !== y.who) {
      found.push(
        `${label}: the export prints a (${x.who} ...) root here and the twin a (${y.who} ...) root`,
      );
      return;
    }
    differs(label, 'its token stream', x.tokens, y.tokens, showTokens, sameList);
  });

  // A target with several writers carries their order in the text, and
  // that order is part of what the score says: between two tracks it
  // decides whose value stands, and the brief asks for the idle writer
  // followed by its trigger.
  const writersOn = (score) => {
    const by = new Map();
    for (const root of score.order) {
      if (root.kind === 'track' || root.kind === 'trigger') {
        by.set(root.who, [...(by.get(root.who) ?? []), root.kind]);
      }
    }
    return by;
  };
  const mine = writersOn(a);
  const theirs = writersOn(b);
  for (const target of new Set([...mine.keys(), ...theirs.keys()])) {
    const x = mine.get(target) ?? [];
    const y = theirs.get(target) ?? [];
    if ((x.length > 1 || y.length > 1) && !sameList(x, y)) {
      found.push(
        `target ${target}: the export writes it ${x.join(' then ')} ` +
          `and the twin ${y.join(' then ')}`,
      );
    }
  }

  return found;
}

// The brief's table

const ORIGINAL = Object.freeze({
  cameraSettles: 23,
  launches: [23, 31, 39],
  pullback: [24, 28],
  formationChanges: [30.5, 38.5],
});

/** The "Acceptance and handoff" table, pinned as the brief states it and
 * keyed by the oracle's edit name, which is what a case declares. The
 * second row is "Chorus start only, moved to 26" and the third is
 * "Original, repeat only, two repeats". `rename-close` is the Original
 * row: the same score with a section renamed and moved. */
export const BRIEF_ROWS = Object.freeze({
  baseline: ORIGINAL,
  'rename-close': ORIGINAL,
  alternate: Object.freeze({
    cameraSettles: 25,
    launches: [25, 33, 41],
    pullback: [26, 30],
    formationChanges: [32.5, 40.5],
  }),
  'repeat-2': Object.freeze({
    cameraSettles: 23,
    launches: [23, 31],
    pullback: [24, 28],
    formationChanges: [30.5, 38.5],
  }),
});

/**
 * The brief's row for one score, read off its writers: the camera settles
 * where the `zoom` track's last key is, the launches are the `jumpPacket`
 * trigger's onsets, the pullback is its track's keys and the formation
 * changes are that track's second and third keys. All in beats.
 *
 * @param {ReturnType<typeof readScore>} score
 */
export function briefRow(score) {
  const trackOn = (target) => score.tracks.find((track) => track.who === target);
  const beats = (positions) =>
    positions
      ? positions.map((position) => (position?.tick == null ? null : position.tick / score.tpb))
      : null;
  const zoom = trackOn('zoom');
  const pullback = trackOn('pullback');
  const formation = trackOn('formation');
  const trigger = score.triggers.find((item) => item.who === 'jumpPacket');
  return {
    cameraSettles: zoom && zoom.keys.length > 0 ? beats([zoom.keys.at(-1).at])[0] : null,
    launches: beats(trigger?.at),
    pullback: beats(pullback?.keys.map((key) => key.at)),
    formationChanges: beats(formation?.keys.slice(1, 3).map((key) => key.at)),
  };
}

/** One row as four cells, in the brief's column order: camera settles,
 * launches, pullback, formation changes. The pullback prints as a span
 * when it has the two keys the brief's table shows. */
export function rowCells(row) {
  const list = (values) =>
    values === null ? 'nothing' : values.map((value) => String(value)).join(', ');
  const pullback =
    row.pullback?.length === 2 ? `${row.pullback[0]}-${row.pullback[1]}` : list(row.pullback);
  const settles = row.cameraSettles === null ? 'nothing' : String(row.cameraSettles);
  return [settles, list(row.launches), pullback, list(row.formationChanges)];
}
