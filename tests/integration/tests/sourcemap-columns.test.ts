import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { basename, join } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

// Every `mark-…` string is written once. In each output its place must lead back to it, also
// where many modules share a line.
const files: Record<string, string> = {
  'entry.ts': `"use client";
import { first } from './first';
import { second } from './second';
import cjs from './one.cjs';
import * as other from './two.cjs';
import './asset';
import './flow-comment.js';
import './tag-comment.jsx';

console.log('mark-entry', first('mark-first-argument'), second(), cjs.one(), other.two);
import('./lazy').then((lazy) => console.log('mark-after-lazy', lazy.value));
import('./late.cjs').then(
  (late) => console.log('mark-after-late', late.default),
  () => console.log('mark-late-failed'),
);
export const exported = 'mark-exported';
`,
  'first.ts': `// 한글 주석 😀
import { shared } from './shared';
export function first(name: string): string {
  return shared('mark-first-😀', name) + 'mark-first-end';
}
console.log('mark-first-effect');
`,
  'second.ts': `import { shared } from './shared';
export const second = () => shared('mark-second', \`\${'mark-second-template'}
  \${'mark-second-line'}\`);
console.log('mark-second-effect');
`,
  'shared.ts': `let count = 0;
export const shared = (text: string, name: string) => {
  count++;
  return text + 'mark-shared' + name + count;
};
`,
  'one.cjs': `const two = require('./two.cjs');
exports.one = function () {
  return 'mark-one' + two.two;
};
`,
  'two.cjs': `exports.two = 'mark-two';
function unused() {
  return arguments.length;
}
exports.count = unused('mark-two-argument');
`,
  'asset.ts': `import { shared } from './shared';
console.log(shared('mark-asset', 'x'));
export {};
`,
  'lazy.ts': `import { shared } from './shared';
import cjs from './one.cjs';
export function inner() {
  return 'mark-lazy-inner';
}
export const value = shared('mark-lazy', inner() + cjs.one());
`,
  'late.cjs': `module.exports = 'mark-late';
`,
  // The lines of these comments count as well for what stands behind them.
  'flow-comment.js': `// @flow
/*::
type Name = {
  first: string,
};
*/
console.log('mark-after-flow-comment');
`,
  'tag-comment.jsx': `/** @jsx tag */
const tag = (name, props) => props.title;
console.log(
  <a
    /* one
       two */
    title={'mark-after-tag-comment'}
  />,
);
`,
};

let dir: string;
let cleanup: () => Promise<void>;
beforeEach(async () => {
  ({ dir, cleanup } = await createFixture(files));
});
afterEach(() => cleanup());

function wrongPlaces(file: string, marks: Map<string, number>, sources = files): string[] {
  const map = new SourceMap(JSON.parse(readFileSync(`${file}.map`, 'utf8')));
  const wrong: string[] = [];
  readFileSync(file, 'utf8')
    .split('\n')
    .forEach((code, line) => {
      for (const { 0: found, 2: mark, index } of code.matchAll(/(["'`])(mark-[^"'`]+)\1/gu)) {
        marks.set(mark, (marks.get(mark) ?? 0) + 1);
        const { originalSource, originalLine, originalColumn } = map.findEntry(line, index);
        const source = sources[basename(originalSource ?? '')]?.split('\n')[originalLine] ?? '';
        if (!source.slice(originalColumn).startsWith(`'${mark}'`))
          wrong.push(
            `${basename(file)}:${line + 1}:${index} ${found} -> ${originalSource}:${originalLine + 1}:${originalColumn}`,
          );
      }
    });
  return wrong;
}

describe('source maps lead to the exact place of a text', () => {
  const single = ['-o', 'out/entry.js'];
  const split = ['--splitting', '--outdir', 'out'];
  for (const [name, args] of Object.entries({
    'one line per statement': single,
    minified: ['--minify', ...single],
    'minified CommonJS': ['--minify', '--format=cjs', '--platform=node', ...single],
    'minified ES module': ['--minify', '--format=esm', ...single],
    'minified for ES5': ['--minify', '--target=es5', ...single],
    'minified after a banner': ['--minify', '--banner:js=/* 가 */ var banner;', ...single],
    'minified with a line limit': ['--minify', '--line-limit=80', ...single],
    chunks: ['--format=esm', ...split],
    'minified chunks': ['--minify', '--format=esm', ...split],
    'minified CommonJS chunks': ['--minify', '--format=cjs', '--platform=node', ...split],
    'minified script chunks': ['--minify', '--format=iife', ...split],
    'one file per module': ['--minify', '--format=esm', '--preserve-modules', '--outdir', 'out'],
    'one CommonJS file per module': [
      '--minify',
      '--format=cjs',
      '--platform=node',
      '--preserve-modules',
      '--outdir',
      'out',
    ],
  })) {
    test(name, async () => {
      const build = await runZntcInDir(dir, ['--bundle', 'entry.ts', '--sourcemap', ...args]);
      expect(build.exitCode, build.stderr).toBe(0);
      const marks = new Map<string, number>();
      const outputs = readdirSync(join(dir, 'out'), { recursive: true, encoding: 'utf8' });
      const wrong = outputs
        .filter((file) => file.endsWith('.js'))
        .flatMap((file) => wrongPlaces(join(dir, 'out', file), marks));
      expect(wrong).toEqual([]);
      const written = Object.values(files)
        .join('')
        .match(/'mark-[^']+'/gu)!;
      expect([...marks.keys()].sort()).toEqual(written.map((mark) => mark.slice(1, -1)).sort());
    });
  }
});

describe('source maps follow the code that Module Federation puts in front of a host', () => {
  const host: Record<string, string> = {
    'host.ts': `import Widget from 'app/Widget';
console.log('mark-host', Widget);
import('app/Late').then(
  (late) => console.log('mark-remote', late),
  () => console.log('mark-remote-failed'),
);
import('./local').then((local) => console.log('mark-after-local', local.value));
`,
    'local.ts': `import Widget from 'app/Widget';
export const value = import('app/Late').then((late) => ['mark-local', Widget, late]);
`,
    'mf-manifest.json':
      '{"name":"app","exposes":[{"name":"./Widget"},{"name":"./Late"}],"shared":[]}',
    'zntc.config.json': '{"mf":{"name":"host","remotes":{"app":"app@./mf-manifest.json"}}}',
  };
  for (const minify of [[], ['--minify']]) {
    for (const output of [
      ['-o', 'out/host.js'],
      ['--splitting', '--outdir', 'out'],
    ]) {
      test([...minify, output[0]].join(' '), async () => {
        const fixture = await createFixture(host);
        try {
          const build = await runZntcInDir(fixture.dir, [
            '--bundle',
            'host.ts',
            '--format=iife',
            '--sourcemap',
            ...minify,
            ...output,
          ]);
          expect(build.exitCode, build.stderr).toBe(0);
          const marks = new Map<string, number>();
          const wrong = readdirSync(join(fixture.dir, 'out'))
            .filter((file) => file.endsWith('.js'))
            .flatMap((file) => wrongPlaces(join(fixture.dir, 'out', file), marks, host));
          expect(wrong).toEqual([]);
          expect([...marks.keys()].sort()).toEqual([
            'mark-after-local',
            'mark-host',
            'mark-local',
            'mark-remote',
            'mark-remote-failed',
          ]);
        } finally {
          await fixture.cleanup();
        }
      });
    }
  }
});

test('parallel Module Federation preloads keep the serial order and binding indices', async () => {
  // Both the single bundle and the split entry chunk must start parallel emitters.
  const names = Array.from({ length: 48 }, (_, i) => `A${i}`);
  const specs = ['Widget', ...names];
  const fixture = await createFixture({
    'host.ts': names.map((name) => `import './${name}';`).join('\n'),
    ...Object.fromEntries(
      names.map((name) => [
        `${name}.ts`,
        `import W from 'app/Widget'; import A from 'app/${name}'; console.log(W, A);`,
      ]),
    ),
    'mf-manifest.json': JSON.stringify({
      name: 'app',
      exposes: specs.map((name) => ({ name: `./${name}` })),
      shared: [],
    }),
    'zntc.config.json': '{"mf":{"name":"host","remotes":{"app":"app@./mf-manifest.json"}}}',
  });
  try {
    for (const split of [false, true]) {
      let serial: string[] | undefined;
      for (const jobs of [1, 8]) {
        const dir = `out-${split}-${jobs}`;
        const result = await runZntcInDir(fixture.dir, [
          '--bundle',
          'host.ts',
          '--format=iife',
          '--sourcemap',
          '--minify',
          `--jobs=${jobs}`,
          ...(split ? ['--splitting', '--outdir', dir] : ['-o', `${dir}/host.js`]),
        ]);
        expect(result.exitCode, result.stderr).toBe(0);
        const out = join(fixture.dir, dir);
        const js = readdirSync(out)
          .filter((file) => file.endsWith('.js'))
          .map((file) => readFileSync(join(out, file), 'utf8'))
          .join('\n');
        const loads = [...js.matchAll(/__mfGuardedLoad\("app\/(\w+)"\)/g)].map((m) => m[1]!);
        expect([...loads].sort()).toEqual([...specs].sort());
        if (serial) expect(loads).toEqual(serial);
        else serial = loads;
        const assignments = loads.map(
          (name, i) => `globalThis.__mf_remote_app_${name}=__mfm[${i}];`,
        );
        expect(js).toContain(`then(function(__mfm){${assignments.join('')}})`);
      }
    }
  } finally {
    await fixture.cleanup();
  }
});
