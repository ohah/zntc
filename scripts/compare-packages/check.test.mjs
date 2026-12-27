import assert from 'node:assert/strict';
import { test } from 'node:test';
import { openUndeclared } from './check.mjs';

const undeclared = openUndeclared(import.meta.dirname);

test('a folded typeof guard skips only the reads that cannot run', () => {
  const text = `
    const optional = "undefined" == "function" && loader;
    if ("function" === "undefined" && loader.amd) loader(optional);
    else fallback(optional);
    "undefined"=="function"&&loader.amd?loader():fallback();
  `;
  for (const type of ['script', 'module']) {
    assert.deepEqual(undeclared(text, type), ['fallback']);
    assert.deepEqual(undeclared(text + 'function later() { loader() }', type), [
      'fallback',
      'loader',
    ]);
  }
});

test('unknown conditions, coercion and reachable branches still require declarations', () => {
  const text = `
    if (testType === "function" && first.amd) first();
    if ("string" == "string" && second.amd) second();
    if ("1" == 1) third();
    if ("a" != "b") fourth();
    "a" === "b" || fifth();
    if ("a" === "b" && typeof sixth === "function") sixth();
    sixth();
  `;
  assert.deepEqual(undeclared(text, 'module'), [
    'fifth',
    'first',
    'fourth',
    'second',
    'sixth',
    'testType',
    'third',
  ]);
});
