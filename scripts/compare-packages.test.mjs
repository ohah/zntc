import assert from 'node:assert/strict';
import { test } from 'node:test';
import { idOf, reportBehaviour } from './compare-packages/behaviour.mjs';

const mode = { platform: 'react-native', format: 'iife', minify: true };
const configured = { ...mode, conditions: ['module'] };
const names = ['part', 'whole'];
const all = names.map((name) => ({ name, forms: [mode], configured }));
const expected = [{ packages: names, mode, message: 'missing default' }];
const ok = { output: 'registered' };

function results() {
  const node = {};
  const ours = {};
  for (const name of names) {
    node[name] = ok;
    ours[idOf(name, mode)] = { error: 'missing default' };
    ours[idOf(name, configured, true)] = ok;
  }
  return { node, ours, other: {} };
}

test('each program sharing an expected error must still produce that error', (t) => {
  t.mock.method(console, 'log', () => {});
  const runs = results();
  assert.equal(reportBehaviour(all, runs, { expected }), true);
  assert.equal(reportBehaviour(all.slice(0, 1), runs, { expected }), true);
  for (const unexpected of [ok, { error: 'another error' }, { build: 'compiler crashed' }]) {
    runs.ours[idOf('part', mode)] = unexpected;
    assert.equal(reportBehaviour(all, runs, { expected }), false);
  }
});

test('a configured build must match Node even if its default error is expected', (t) => {
  t.mock.method(console, 'log', () => {});
  const runs = results();
  for (const result of [undefined, { output: 'wrong' }, { error: 'missing default' }]) {
    runs.ours[idOf('part', configured, true)] = result;
    assert.equal(reportBehaviour(all, runs, { expected }), false);
  }
});
