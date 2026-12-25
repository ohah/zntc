// What the bundler comparisons share (bench-web.mjs, bench-rn.mjs): when a measurement may start, and
// one table for the results.

import { cpus, loadavg, release, totalmem } from 'node:os';

export const machine = () => ({
  cpu: cpus()[0].model,
  cores: cpus().length,
  memoryGB: Math.round(totalmem() / 2 ** 30),
  system: `${process.platform} ${release()}`,
  node: process.version,
});

// ---- When to measure

/** Other work keeps the machine busy, so that a measurement would show that work, too. */
export class Busy extends Error {}

/** Throws unless the machine had little to do during the last minute. */
export function refuseLoad(limit = cpus().length / 4) {
  const load = loadavg()[0];
  if (load > limit) throw new Busy(`The load is ${load.toFixed(1)}, more than ${limit}.`);
}

/** Waits until others use less than `share` of all cores, and returns what they use. The load average
 *  is no help here: the last measurement is still in it. */
export async function quiet(share = 0.15, limit = 300_000) {
  const wait = (ms) => new Promise((done) => setTimeout(done, ms));
  const times = () => {
    let idle = 0;
    let all = 0;
    for (const { times: t } of cpus()) {
      idle += t.idle;
      all += t.user + t.nice + t.sys + t.irq + t.idle;
    }
    return { idle, all };
  };
  for (const end = Date.now() + limit; ; ) {
    const before = times();
    await wait(1000);
    const after = times();
    const busy = 1 - (after.idle - before.idle) / (after.all - before.all);
    if (busy < share) return Number(busy.toFixed(3));
    if (Date.now() > end) throw new Busy('Other work keeps the machine busy.');
    await wait(2000);
  }
}

// ---- The table

export function median(list) {
  const sorted = [...list].sort((a, b) => a - b);
  const half = sorted.length >> 1;
  return sorted.length % 2 ? sorted[half] : (sorted[half - 1] + sorted[half]) / 2;
}

/** With fewer values, the range says nothing about how much a time varies. */
const ENOUGH = 3;

/**
 * The place of every bundler in one row. One is behind another only if all its values are worse than
 * all values of the other, so those whose ranges overlap share a place.
 *
 * @param {Record<string, number[]>} values
 * @param {{ exact?: boolean, larger?: boolean }} [row] exact: the same in every run, as a size is.
 * @returns {Record<string, number> | null} null: too few values to tell.
 */
export function places(values, { exact = false, larger = false } = {}) {
  const sign = larger ? -1 : 1;
  const ranges = Object.entries(values)
    .filter(([, list]) => list.length > 0)
    .map(([name, list]) => {
      const signed = list.map((value) => value * sign);
      return { name, low: Math.min(...signed), high: Math.max(...signed), count: list.length };
    });
  if (ranges.length < 2 || (!exact && ranges.some(({ count }) => count < ENOUGH))) return null;
  return Object.fromEntries(
    ranges.map(({ name, low }) => [name, 1 + ranges.filter(({ high }) => high < low).length]),
  );
}

const UNITS = {
  ms: (scale) =>
    scale >= 1000
      ? (value) => `${(value / 1000).toFixed(2)} s`
      : (value) => `${value.toFixed(value < 10 ? 1 : 0)} ms`,
  bytes: (scale) =>
    scale >= 1e6
      ? (value) => `${(value / 1e6).toFixed(2)} MB`
      : (value) => `${(value / 1e3).toFixed(1)} kB`,
  count: () => (value) => String(Math.round(value)),
};

/**
 * One table: a column for each bundler, a row for each thing that was measured, and at the end who
 * is first and where `own` stands.
 *
 * @param {{ name: string, versions: Record<string, string> }[]} bundlers
 * @param {{ title: string, unit: 'ms' | 'bytes' | 'count', values: Record<string, number[]>,
 *   exact?: boolean, larger?: boolean, unranked?: boolean, notes?: Record<string, number> }[]} rows
 *   notes: the number of a remark for a bundler. unranked: nobody is better, for example a count.
 */
export function table(bundlers, rows, own = 'zntc') {
  const heads = bundlers.map(({ name, versions }) =>
    [name, ...Object.entries(versions).map(([key, version]) => `${key} ${version}`)].join('<br>'),
  );
  const lines = [
    `| | ${heads.join(' | ')} | 1위 | ZNTC |`,
    `| --- |${' --: |'.repeat(heads.length)} --- | --- |`,
  ];
  for (const row of rows) {
    const measured = Object.entries(row.values).filter(([, list]) => list.length > 0);
    if (measured.length === 0) continue;
    const medians = Object.fromEntries(measured.map(([name, list]) => [name, median(list)]));
    const show = UNITS[row.unit](Math.min(...Object.values(medians)));
    const cells = bundlers.map(({ name }) => {
      const list = row.values[name] ?? [];
      if (list.length === 0) return '-';
      const low = show(Math.min(...list));
      const high = show(Math.max(...list));
      const note = row.notes?.[name] ? ` [${row.notes[name]}]` : '';
      return `${show(medians[name])}${low === high ? '' : ` (${low}~${high})`}${note}`;
    });
    lines.push(`| ${[row.title, ...cells, ...standing(row, medians, own)].join(' | ')} |`);
  }
  return lines;
}

/** The last two cells of a row. */
function standing(row, medians, own) {
  if (row.unranked) return ['-', '-'];
  const place = places(row.values, row);
  if (!place) return ['표본 부족', '-'];
  const order = Object.keys(place).sort((a, b) =>
    row.larger ? medians[b] - medians[a] : medians[a] - medians[b],
  );
  const first = order.filter((name) => place[name] === 1);
  if (!place[own]) return [first.join(', '), '값 없음'];
  const ratio = (a, b) => `${(Math.max(a, b) / Math.min(a, b)).toFixed(2)}배`;
  if (place[own] > 1)
    return [
      first.join(', '),
      `${place[own]}위 (${order[0]}의 ${(medians[own] / medians[order[0]]).toFixed(2)}배)`,
    ];
  if (first.length > 1) return [first.join(', '), '공동 1위'];
  return [own, `1위 (다음은 ${order[1]}, ${ratio(medians[own], medians[order[1]])})`];
}
