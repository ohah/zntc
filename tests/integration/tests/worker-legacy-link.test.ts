import { describe, expect, test } from 'bun:test';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

const cases = [
  {
    name: 'cyclic import before and after lexical initialization',
    worker: 'import { read } from "./dep.js"; export let value = 42; console.log(read());',
    dependency: `
      import { value } from "./worker.js";
      try { console.log(value); } catch (error) { console.log(error.name); }
      export function read() { return value; }
    `,
    expected: 'ReferenceError\n42',
  },
  {
    name: 'anonymous default function imported from a dependency',
    worker: 'import fn from "./dep.js"; console.log(fn.name, fn());',
    dependency: 'export default function () { return 42; }',
    expected: 'default 42',
  },
  {
    name: 'anonymous default function observed before the worker entry executes',
    worker: 'import "./dep.js"; export default function () { return 42; }',
    dependency: 'import fn from "./worker.js"; console.log(fn.name, fn());',
    expected: 'default 42',
  },
];

describe('ES5 module worker post-link lowering', () => {
  for (const { name, worker, dependency, expected } of cases) {
    for (const minify of [false, true]) {
      test(`${name} (${minify ? 'minified' : 'plain'})`, async () => {
        const { dir, cleanup } = await createFixture({
          'package.json': '{"type":"module"}',
          'worker.js': worker,
          'dep.js': dependency,
          'main.js': 'new Worker(new URL("./worker.js", import.meta.url), { type: "module" });',
          // Execute the emitted parent so Node loads the actual rewritten Worker URL.
          'launch.js': `
            import { Worker } from "node:worker_threads";
            globalThis.Worker = Worker;
            await import("./dist/main.js");
          `,
        });
        try {
          const original = await runNode(join(dir, 'worker.js'));
          expect(original.stdout).toBe(expected);
          for (const entry of ['worker.js', 'main.js']) {
            const output = entry === 'worker.js' ? 'standalone.js' : 'main.js';
            const result = await runZntc([
              '--bundle',
              join(dir, entry),
              '--format=esm',
              '--platform=browser',
              '--target=es5',
              ...(minify ? ['--minify'] : []),
              '-o',
              join(dir, 'dist', output),
            ]);
            expect(result.exitCode, result.stderr).toBe(0);
          }
          const standalone = await runNode(join(dir, 'dist/standalone.js'));
          expect(standalone.stdout).toBe(original.stdout);
          expect((await runNode(join(dir, 'launch.js'))).stdout).toBe(standalone.stdout);
        } finally {
          await cleanup();
        }
      });
    }
  }
});
