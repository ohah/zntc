import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { build } from '@zntc/core';
import { createFixture, runNode } from './helpers';

const make = 'function make(x) { return function(y) { return x(y); }; }';
const arrow = 'const make = x => y => x(y);';
const effect = "console.log('effect')";
const heavy = "import { heavy } from './heavy.js';";
const fromFile = "import { make } from './make.js';";

async function check(
  body: string,
  argument: string,
  minify: boolean,
  expected: string,
  source = make,
) {
  const fixture = await createFixture({
    'entry.js': "import { used } from './lib.js'; console.log(used);",
    'lib.js': `${heavy} ${body} export const unused = make(${argument}); export const used = 1;`,
    'make.js': 'export ' + source,
    'heavy.js': "export function heavy(){ console.log('HEAVY'); }",
  });
  try {
    const result = await build({
      entryPoints: [join(fixture.dir, 'entry.js')],
      minify,
      write: false,
      platform: 'browser',
      format: 'esm',
    });
    expect(result.errors).toEqual([]);
    const code = result.outputFiles![0]!.text;
    if (expected === '1') expect(code).not.toContain('HEAVY');
    const file = join(fixture.dir, 'bundle.mjs');
    await Bun.write(file, code);
    expect((await runNode(file)).stdout.trim()).toBe(expected);
  } finally {
    await fixture.cleanup();
  }
}

for (const minify of [true, false]) {
  test.each([
    ['declaration', make, 'heavy', '1'],
    ['arrow', arrow, 'heavy', '1'],
    ['import', fromFile, 'heavy', '1'],
    ['argument call', make, 'heavy()', 'HEAVY\n1'],
    ['parameter default', `function make(x = ${effect}) { return () => x; }`, '', 'effect\n1'],
    ['destructuring', `function make({a = ${effect}}) { return () => a; }`, '{}', 'effect\n1'],
    ['body call', `function make(x) { ${effect}; return () => x; }`, 'heavy', 'effect\n1'],
    ['calls argument', 'function make(x) { return x(); }', 'heavy', 'HEAVY\n1'],
    ['reassignment', `${make} make = x => x();`, 'heavy', 'HEAVY\n1'],
    ['spread', make, '{...{ a:heavy() }}', 'HEAVY\n1'],
  ])(`unused factory, minify=${minify}, %s`, async (_, body, argument, output) => {
    await check(body, argument, minify, output);
  });
  test(`a reassigned export can have effects, minify=${minify}`, async () => {
    await check(fromFile, 'heavy', minify, 'HEAVY\n1', make + ' make = x => x();');
  });
}
