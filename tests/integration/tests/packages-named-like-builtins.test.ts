import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

// `events` is a module of Node, `events/` and `events/events.js` are the package with this name.
describe('packages named like modules of Node', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  let out: string;
  beforeAll(async () => {
    // The outputs are in a folder without node_modules, so they have to contain the packages.
    out = mkdtempSync(join(tmpdir(), 'named-like-builtins-'));
    fixture = await createFixture({
      'package.json': '{}',
      'node_modules/events/package.json': '{ "main": "./events.js" }',
      'node_modules/events/events.js': "exports.from = 'package';",
      'node_modules/buffer/package.json': '{ "main": "./index.js" }',
      'node_modules/buffer/index.js':
        "exports.from = 'package'; exports.max = 'package';",
      'main.cjs': `console.log(require('events/').from, require('events/events.js').from, require('buffer/').max,
        typeof require('events').once, typeof require('fs/promises').readFile, typeof require('path/posix').join);`,
      'main.mjs': `import { from } from 'events/events.js'; import * as buffer from 'buffer/index.js'; import { max } from 'buffer/';
        import { once } from 'events'; import { readFile } from 'fs/promises'; import { join } from 'node:path/posix';
        console.log(from, buffer.from, max, typeof once, typeof readFile, typeof join);`,
    });
  });
  afterAll(async () => {
    rmSync(out, { recursive: true });
    await fixture.cleanup();
  });

  for (const entry of ['main.cjs', 'main.mjs']) {
    for (const flags of [['--format=esm'], ['--format=cjs'], ['--format=esm', '--splitting']]) {
      test([entry, ...flags].join(' '), async () => {
        const dir = join(out, [entry, ...flags].join(''));
        mkdirSync(dir);
        const type = flags[0] === '--format=esm' ? 'module' : 'commonjs';
        writeFileSync(join(dir, 'package.json'), JSON.stringify({ type }));
        const target = flags.length > 1 ? ['--outdir', dir] : ['-o', join(dir, 'main.js')];
        const args = ['--bundle', join(fixture.dir, entry), '--platform=node', ...flags, ...target];
        const built = await runZntc(args);
        expect(built.exitCode, built.stderr).toBe(0);
        const run = await runNode(join(dir, 'main.js'));
        expect(run.stdout).toBe('package package package function function function');
      });
    }
  }
});
