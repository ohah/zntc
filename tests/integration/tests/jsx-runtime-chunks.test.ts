import { afterEach, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';

import { createFixture, runZntc } from './helpers';

// The JSX transform imports its runtime itself. With a route that is loaded later the runtime is in
// a chunk of its own, and the pages have to get it from there.

let cleanup: (() => Promise<void>) | undefined;
afterEach(async () => {
  await cleanup?.();
  cleanup = undefined;
});

const files = {
  'package.json': '{"type":"module"}',
  'main.jsx': [
    "const lazy = () => import('./lazy.jsx');",
    'const page = <main><h1>home</h1></main>;',
    'lazy().then(({ default: Lazy }) => console.log(JSON.stringify([page, <Lazy key="a" />, Lazy()])));',
  ].join('\n'),
  'lazy.jsx': 'export default function Lazy() { return <><p>lazy</p></>; }',
  'node_modules/tiny/package.json': '{"name":"tiny"}',
  'node_modules/tiny/jsx-runtime.js': [
    "const element = (type, props, key) => ({ type: typeof type === 'function' ? 'component' : type, props, key });",
    "Object.assign(exports, { jsx: element, jsxs: element, Fragment: 'fragment' });",
  ].join('\n'),
  'node_modules/tiny/jsx-dev-runtime.js':
    "exports.jsxDEV = (type, props, key) => ({ type: typeof type === 'function' ? 'component' : type, props, key }); exports.Fragment = 'fragment';",
};

const expected = [
  { type: 'main', props: { children: { type: 'h1', props: { children: 'home' } } } },
  { type: 'component', props: {}, key: 'a' },
  { type: 'fragment', props: { children: { type: 'p', props: { children: 'lazy' } } } },
];

describe('the automatic JSX runtime in split output', () => {
  const modes: Array<[name: string, flags: string[]]> = [
    ['esm', []],
    ['minified', ['--minify']],
    ['es5', ['--target=es5']],
    ['development runtime', ['--jsx=automatic-dev']],
  ];
  for (const [name, flags] of modes) {
    test(name, async () => {
      const fixture = await createFixture(files);
      cleanup = fixture.cleanup;
      const out = join(fixture.dir, 'out');
      const built = await runZntc([
        '--bundle',
        join(fixture.dir, 'main.jsx'),
        '--format=esm',
        '--splitting',
        '--jsx=automatic',
        '--jsx-import-source=tiny',
        '--outdir',
        out,
        ...flags,
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const run = spawnSync('node', [join(out, 'main.js')], { encoding: 'utf8' });
      expect(run.stderr).toBe('');
      expect(JSON.parse(run.stdout)).toEqual(expected);
    });
  }
});
