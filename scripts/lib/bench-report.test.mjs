import assert from 'node:assert/strict';
import { test } from 'node:test';

import { median, places, table } from './bench-report.mjs';

test('median', () => {
  assert.equal(median([3, 1, 2]), 2);
  assert.equal(median([4, 1, 2, 3]), 2.5);
});

test('overlapping ranges share a place', () => {
  const values = { a: [10, 11, 14], b: [13, 15, 16], c: [20, 21, 22], d: [21, 25, 30] };
  assert.deepEqual(places(values), { a: 1, b: 1, c: 3, d: 3 });
});

test('too few values are no ranking, unless a value is the same in every run', () => {
  assert.equal(places({ a: [1, 2], b: [5, 6, 7] }), null);
  assert.deepEqual(places({ a: [1], b: [5] }, { exact: true }), { a: 1, b: 2 });
  assert.equal(places({ a: [1, 2, 3], b: [] }), null);
});

test('larger can be better', () => {
  assert.deepEqual(places({ a: [1], b: [5] }, { exact: true, larger: true }), { a: 2, b: 1 });
});

test('table', () => {
  const bundlers = ['zntc', 'other', 'third'].map((name) => ({
    name,
    versions: { [name]: '1.0.0' },
  }));
  const [head, , time, size, tie, absent] = table(bundlers, [
    { title: '빌드', unit: 'ms', values: { zntc: [1500, 1600, 1700], other: [800, 900, 950] } },
    { title: 'JS', unit: 'bytes', exact: true, values: { zntc: [900_000], other: [1_800_000] } },
    {
      title: '재빌드',
      unit: 'ms',
      values: { zntc: [5, 6, 7], other: [7, 8, 9], third: [30, 31, 32] },
    },
    {
      title: '개발',
      unit: 'ms',
      values: { other: [5, 6, 7], third: [30, 31, 32] },
      notes: { third: 1 },
    },
  ]);
  assert.equal(
    head,
    '| | zntc<br>zntc 1.0.0 | other<br>other 1.0.0 | third<br>third 1.0.0 | 1위 | ZNTC |',
  );
  assert.equal(
    time,
    '| 빌드 | 1600 ms (1500 ms~1700 ms) | 900 ms (800 ms~950 ms) | - | other | 2위 (other의 1.78배) |',
  );
  assert.equal(size, '| JS | 900.0 kB | 1800.0 kB | - | zntc | 1위 (다음은 other, 2.00배) |');
  assert.equal(
    tie,
    '| 재빌드 | 6.0 ms (5.0 ms~7.0 ms) | 8.0 ms (7.0 ms~9.0 ms) | 31 ms (30 ms~32 ms) | zntc, other | 공동 1위 |',
  );
  assert.equal(
    absent,
    '| 개발 | - | 6.0 ms (5.0 ms~7.0 ms) | 31 ms (30 ms~32 ms) [1] | other | 값 없음 |',
  );
});
