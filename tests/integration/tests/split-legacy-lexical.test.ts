import { describe, expect, test } from 'bun:test';
import { readdir } from 'node:fs/promises';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

type Format = 'esm' | 'cjs' | 'iife';

async function checkSplit(
  files: Record<string, string>,
  expected: string,
  format: Format,
  minify: boolean,
  secondFirst = false,
) {
  const { dir, cleanup } = await createFixture({
    'package.json': JSON.stringify({ type: format === 'esm' ? 'module' : 'commonjs' }),
    ...files,
    // The IIFE runtime requires the shared factories to be registered first.
    'launch.cjs': `
      for (const name of require("node:fs").readdirSync(__dirname + "/dist")) {
        if (name.startsWith("chunk-") && name.endsWith(".js")) require("./dist/" + name);
      }
      require("./dist/entry.js");
    `,
  });
  try {
    const source = await runNode(join(dir, 'entry.mjs'));
    expect(source.stdout).toBe(expected);
    const dist = join(dir, 'dist');
    const entries = [join(dir, 'entry.mjs')];
    if (files['second.mjs']) entries.push(join(dir, 'second.mjs'));
    if (secondFirst) entries.reverse();
    const result = await runZntc([
      '--bundle',
      ...entries,
      '--splitting',
      '--target=es5',
      `--format=${format}`,
      ...(minify ? ['--minify'] : []),
      '--outdir',
      dist,
    ]);
    expect(result.exitCode, result.stderr).toBe(0);
    expect((await readdir(dist)).some((name) => /^chunk-.*\.js$/.test(name))).toBe(true);
    const output = await runNode(
      format === 'iife' ? join(dir, 'launch.cjs') : join(dist, 'entry.js'),
    );
    expect(output.stdout).toBe(source.stdout);
  } finally {
    await cleanup();
  }
}

describe('ES5 split lexical bindings', () => {
  const shared = 'console.log("shared"); export const x = 42;';
  const peer = `
    import { read } from "./entry.mjs";
    try { console.log(read()); } catch (error) { console.log(error.name); }
  `;
  const second = 'import { x } from "./shared.mjs"; console.log(x);';
  const reader = 'export function read() { return x; } console.log(read());';
  const loadPeer = 'import "./peer.mjs";';
  const loadShared = 'import { x } from "./shared.mjs";';

  for (const [name, entrySource, peerSource] of [
    ['the provider comes first', loadShared + loadPeer + reader, peer],
    [
      'the peer also imports the provider',
      loadPeer + loadShared + reader,
      'import "./shared.mjs";' + peer,
    ],
    [
      'an earlier side-effect import already ran',
      'import "./shared.mjs";' + loadPeer + loadShared + reader,
      peer,
    ],
  ]) {
    test(`a cyclic reader sees the initialized value when ${name}`, async () => {
      await checkSplit(
        {
          'entry.mjs': entrySource,
          'peer.mjs': peerSource,
          'shared.mjs': shared,
          'second.mjs': second,
        },
        'shared\n42\n42',
        'esm',
        false,
        true,
      );
    });
  }

  for (const minify of [false, true]) {
    const variant = minify ? 'minified' : 'plain';

    test(`a dynamic consumer can read a shared const (${variant})`, async () => {
      await checkSplit(
        {
          'entry.mjs': `
            import { greet } from "./shared.mjs";
            console.log(greet);
            import("./heavy.mjs").then(m => m.heavy());
          `,
          'shared.mjs': 'export const greet = 1;',
          'heavy.mjs':
            'import { greet } from "./shared.mjs"; export function heavy() { console.log(greet); }',
        },
        '1\n1',
        'esm',
        minify,
      );
    });

    for (const format of ['esm', 'cjs', 'iife'] as const) {
      test(`a shared let stays live through named and namespace reads (${format}, ${variant})`, async () => {
        await checkSplit(
          {
            'entry.mjs': `
              import { x as value, set } from "./shared.mjs";
              import * as ns from "./shared.mjs";
              const before = value;
              set(41);
              console.log(value + before, ns.x);
            `,
            'shared.mjs': 'export let x = 1; export function set(next) { x = next; }',
            'second.mjs': 'import { x } from "./shared.mjs"; console.log(x);',
          },
          '42 41',
          format,
          minify,
        );
      });

      for (const secondFirst of [false, true]) {
        const order = secondFirst ? 'second first' : 'entry first';
        test(`a cyclic reader runs before the later shared dependency (${format}, ${variant}, ${order})`, async () => {
          await checkSplit(
            {
              'entry.mjs': loadPeer + loadShared + reader,
              'peer.mjs': peer,
              'shared.mjs': shared,
              'second.mjs': second,
            },
            'ReferenceError\nshared\n42',
            format,
            minify,
            secondFirst,
          );
        });
      }
    }
  }
});
