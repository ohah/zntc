import { afterEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildAndRunEntries, createFixture, OUTPUT_LAYOUTS } from './helpers';

// The linker writes these lines, not the printer.
const FILES = {
  'package.json': '{"type":"module"}',
  'node_modules/react/package.json': '{"name":"react","main":"index.js"}',
  'node_modules/react/index.js': 'exports.version = 1;',
  'node_modules/react/jsx-runtime.js':
    "exports.jsx = (type, props) => type + props.children; exports.Fragment = '';",
  'c.cjs': "exports.name = 'name'; exports['a-b'] = 2;",
  'own.js': "import { basename } from 'node:path'; export const own = basename('a/own');",
  'required.cjs': "exports.own = require('./own.js').own;",
  'entry.jsx': `
    import { version } from 'react'; import common, { name, 'a-b' as dashed } from './c.cjs'; import * as all from './c.cjs';
    import path, { sep } from 'node:path'; import * as url from 'node:url'; import { own } from './required.cjs';
    import { own as direct } from './own.js';
    console.log(<b>{version}</b>, common.name, name, dashed, all.name, path.sep === sep, typeof url.URL, own, direct);`,
};

describe('lines for imports with --minify-whitespace', () => {
  let cleanup: (() => Promise<void>) | undefined;
  afterEach(async () => {
    await cleanup?.();
    cleanup = undefined;
  });

  // The other formats have no way to load `node:path`.
  for (const layout of OUTPUT_LAYOUTS.filter(([, format]) => format === 'esm' || format === 'cjs'))
    test(layout.join(' '), async () => {
      const created = await createFixture(FILES);
      cleanup = created.cleanup;
      const args = ['--jsx=automatic', '--minify-whitespace'];
      const [printed] = await buildAndRunEntries(created.dir, ['entry.jsx'], layout, args);
      expect(printed.trim()).toBe('b1 name name 2 name true function own own');
      const out = readdirSync(created.dir).find((name) => name.startsWith('out-'))!;
      for (const name of readdirSync(join(created.dir, out), { recursive: true }) as string[]) {
        if (!name.endsWith('.js')) continue;
        const text = readFileSync(join(created.dir, out, name), 'utf8');
        expect(text.match(/var [\w$]+ = [\w$]*(require|ESM|tE)[^;]*;/g) ?? []).toEqual([]);
      }
    });
});
