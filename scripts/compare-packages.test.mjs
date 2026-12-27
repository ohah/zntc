import assert from 'node:assert/strict';
import { appendFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  entryOf,
  idOf,
  openPackages,
  reportBehaviour,
  runProgram,
  writePrograms,
} from './compare-packages/behaviour.mjs';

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

test('react-query prints the committed result and exits after a delayed first render', async (t) => {
  const folder = mkdtempSync(join(tmpdir(), 'delayed-query-'));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const find = openPackages(undefined, join(import.meta.dirname, '..'));
  const [program] = writePrograms(folder, find, ['react-query']);
  const [[, dom]] = find(['jsdom'], folder);
  const entry = entryOf(program);
  // Hold the same turn past the old 100 ms deadline before React can start rendering.
  appendFileSync(entry, '\nAtomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 200);\n');
  assert.deepEqual(await runProgram(folder, entry, undefined, dom), {
    output: '<b>successloaded</b>',
  });
});
