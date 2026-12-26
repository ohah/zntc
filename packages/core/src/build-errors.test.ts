import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

import {
  describeError,
  eventErrors,
  formatError,
  formatErrors,
  stackPlaces,
} from './build-errors.ts';

// Every host once had wording of its own, and some of them left out the place or the reason.
test('no other file writes the place of an error', () => {
  const packages = join(import.meta.dir, '../..');
  const allowed = new Set([
    'core/src/build-errors.ts',
    // Not build errors: scanner tokens, and what a browser logs.
    'core/bin/zntc.mjs:formatTokenizeOutput',
    'core/bin/verify.mjs',
    // The place inside the message of a plugin, next to the one of the diagnostic.
    'core/index.ts:pluginFailureText',
    // The form in which LogBox of React Native recognizes a syntax error.
    'react-native/src/metro-hmr-adapter.ts:formatBuildError',
  ]);
  const found: string[] = [];
  for (const root of [
    'core/bin',
    'core/src',
    'core',
    'server/src',
    'web/src',
    'react-native/src',
  ]) {
    const files = readdirSync(join(packages, root), { recursive: root !== 'core' }) as string[];
    for (const file of files) {
      if (!/\.(ts|mjs)$/.test(file) || /\.test\.|\.d\.ts$/.test(file)) continue;
      const path = `${root}/${file.replaceAll('\\', '/')}`;
      const source = readFileSync(join(packages, path), 'utf8');
      for (const match of source.matchAll(/\$\{[^}]*line[^}]*\}:\$\{[^}]*col/gi)) {
        const owner = source
          .slice(0, match.index)
          .match(/^(?:export )?function (\w+)/gm)
          ?.at(-1);
        const name = owner?.split(' ').at(-1);
        if (!allowed.has(path) && !allowed.has(`${path}:${name}`)) found.push(`${path}:${name}`);
      }
    }
  }
  expect(found).toEqual([]);
});

describe('build errors as text', () => {
  test('a build result and a watch event read the same', () => {
    const place = { file: '/a.ts', line: 3, column: 4 };
    const text = '/a.ts:3:5: Cannot resolve (./x)';
    expect(formatError({ text: 'Cannot resolve', specifier: './x', location: place })).toBe(text);
    expect(formatError({ message: 'Cannot resolve (./x)', ...place })).toBe(text);
  });

  test('of a stack, only the places are printed', () => {
    const stack = 'Error: at first sight\n    at load (/p.js:1:2)\n    at async run (/q.js:3:4)';
    expect(stackPlaces({ text: 'x', stack })).toBe(
      '    at load (/p.js:1:2)\n    at async run (/q.js:3:4)',
    );
    expect(stackPlaces({ text: 'x' })).toBe('');
    expect(stackPlaces(null)).toBe('');
  });

  test('a place may be incomplete or missing', () => {
    expect(formatError({ message: 'm', file: '/a.ts', line: 3 })).toBe('/a.ts:3:1: m');
    expect(formatError({ message: 'm', file: '/a.ts' })).toBe('/a.ts: m');
    expect(formatError({ message: 'm', file: '', line: 3 })).toBe('m');
  });

  test('any thrown value has a message', () => {
    expect(describeError(null)).toEqual({ place: '', message: 'null' });
    expect(describeError('raw')).toEqual({ place: '', message: 'raw' });
    expect(formatError(new Error('boom'))).toBe('boom');
  });

  test('a long list is cut', () => {
    const errors = Array.from({ length: 12 }, (_, i) => ({ text: `e${i}` }));
    const lines = formatErrors(errors).split('\n');
    expect(lines).toHaveLength(11);
    expect(lines.at(-1)).toBe('... and 2 more');
  });

  test('a failure always has a reason, a success only reports what it has', () => {
    const errors = [{ file: '/a.ts', message: 'm' }];
    expect(eventErrors({ success: true })).toEqual([]);
    expect(eventErrors({ success: true, errors })).toEqual(errors);
    expect(eventErrors({ success: false, error: 'why' })).toEqual([{ text: 'why' }]);
    expect(eventErrors({ hasBlockingErrors: true })).toEqual([{ text: 'Unknown build error' }]);
    expect(formatErrors(eventErrors({ success: false, errors, outputError: 'EACCES' }))).toBe(
      '/a.ts: m\nOutput failed: EACCES',
    );
  });
});
