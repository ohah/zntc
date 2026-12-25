import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// How packages choose between their development and production files.
const live = "process.env.NODE_ENV === 'production'";
const SHAPES: Record<string, string> = {
  'if and else': `if (${live}) { module.exports = require('./prod.js'); } else { module.exports = require('./dev.js'); }`,
  'without blocks': `if (${live}) module.exports = require('./prod.js'); else module.exports = require('./dev.js');`,
  'the other order':
    "if (process.env.NODE_ENV !== 'production') { module.exports = require('./dev.js'); } else { module.exports = require('./prod.js'); }",
  'a directive': `'use strict'; if (${live}) { module.exports = require('./prod.js'); } else { module.exports = require('./dev.js'); }`,
  'a conditional expression': `module.exports = ${live} ? require('./prod.js') : require('./dev.js');`,
  and: `${live} && (module.exports = require('./prod.js'));`,
  or: `${live} || (module.exports = require('./dev.js')); if (${live}) module.exports = require('./prod.js');`,
  'an early return': `if (${live}) { module.exports = require('./prod.js'); return; } module.exports = require('./dev.js');`,
  'else if': `if (process.env.NODE_ENV === 'test') { module.exports = require('./dev.js'); } else if (${live}) { module.exports = require('./prod.js'); } else { module.exports = require('./dev.js'); }`,
  'a function': `(function () { if (${live}) { module.exports = require('./prod.js'); } else { module.exports = require('./dev.js'); } })();`,
  members: `if (${live}) { exports.name = require('./prod.js').name; } else { exports.name = require('./dev.js').name; }`,
  'a literal in the live branch': `if (${live}) { module.exports = { name: 'prod' }; } else { module.exports = require('./dev.js'); }`,
  'a condition without defines':
    "if (true) { module.exports = require('./prod.js'); } else { module.exports = require('./dev.js'); }",
};
const names = Object.keys(SHAPES);

const CALLS: Record<string, [file: string, code: (path: string) => string]> = {
  'import()': ['mjs', (path) => `import('${path}').then((m) => console.log(m.default.name));`],
  import: ['mjs', (path) => `import m from '${path}'; console.log(m.name);`],
  'require()': ['cjs', (path) => `console.log(require('${path}').name);`],
  'import() and import': [
    'mjs',
    (path) =>
      `import m from '${path}'; import('${path}').then((n) => console.log(n.default === m && m.name));`,
  ],
  'import() and require()': [
    'cjs',
    (path) =>
      `const m = require('${path}'); import('${path}').then((n) => console.log(n.default === m && m.name));`,
  ],
};

const MODES: [options: string[], many?: boolean][] = [
  [['--format=esm']],
  [['--format=esm', '--minify']],
  [['--format=esm', '--splitting'], true],
  [['--format=esm', '--splitting', '--minify'], true],
  [['--format=esm', '--preserve-modules'], true],
  [['--format=cjs', '--platform=node']],
  [['--format=cjs', '--platform=node', '--preserve-modules'], true],
  [['--format=iife']],
  [['--format=iife', '--target=es5']],
  [['--format=iife', '--platform=react-native']],
];

describe('a CommonJS file that chooses another one by a constant condition', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    const files: Record<string, string> = {};
    names.forEach((name, index) => {
      files[`f${index}/index.js`] = SHAPES[name]!;
      files[`f${index}/prod.js`] = "exports.name = 'prod';";
      files[`f${index}/dev.js`] = "exports.name = 'dev';";
      Object.values(CALLS).forEach(([extension, code], call) => {
        files[`e${index}-${call}.${extension}`] = code(`./f${index}/index.js`);
      });
    });
    fixture = await createFixture(files);
  });
  afterAll(() => fixture.cleanup());

  describe.each(MODES)('%j', (options, many) => {
    test.each(names)('%s', async (name) => {
      const index = names.indexOf(name);
      const results = await Promise.all(
        Object.entries(CALLS).map(async ([call, [extension]], number) => {
          const base = `e${index}-${number}`;
          const mode = MODES.findIndex((mode) => mode[0] === options);
          const out = join(fixture.dir, 'out', `${base}-${mode}`);
          mkdirSync(out, { recursive: true });
          const type = options[0] === '--format=esm' ? 'module' : 'commonjs';
          writeFileSync(join(out, 'package.json'), JSON.stringify({ type }));
          const built = await runZntc([
            '--bundle',
            join(fixture.dir, `${base}.${extension}`),
            ...options,
            '--define:process.env.NODE_ENV="production"',
            ...(many ? ['--outdir', out] : ['-o', join(out, `${base}.js`)]),
          ]);
          if (built.exitCode !== 0) return `${call}: ${built.stderr}`;
          const result = await runNode(join(out, `${base}.js`)).catch(
            (error: Error) => error.message,
          );
          if (typeof result === 'string') return `${call}: ${result}`;
          return result.stdout === 'prod' ? 'prod' : `${call}: ${result.stdout}`;
        }),
      );
      expect(results.filter((result) => result !== 'prod')).toEqual([]);
    });
  });
});
