import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { createFixture, runZntcInDir } from './helpers';

const BIN = { linux: 'linux64-bin', win32: 'win64-bin' }[process.platform as string] ?? 'osx-bin';
const EXE = process.platform === 'win32' ? 'hermesc.exe' : 'hermesc';

/** React Native version → its bytecode compiler, for each one that is installed. */
function installedCompilers(): Map<string, string> {
  const found = new Map<string, string>();
  // Compilers of more versions: <directory>/0.79/hermesc, <directory>/0.83/hermesc, …
  const directory = process.env.ZNTC_HERMESC_DIR;
  if (directory)
    for (const version of readdirSync(directory))
      if (existsSync(join(directory, version, EXE)))
        found.set(version, join(directory, version, EXE));
  const examples = resolve(import.meta.dir, '../../../examples');
  for (const app of readdirSync(examples)) {
    const modules = join(examples, app, 'node_modules');
    const manifest = join(modules, 'react-native/package.json');
    if (!existsSync(manifest)) continue;
    const { version } = JSON.parse(readFileSync(manifest, 'utf8')) as { version: string };
    for (const path of ['react-native/sdks/hermesc', 'hermes-compiler/hermesc'])
      if (existsSync(join(modules, path, BIN, EXE)))
        found.set(version, join(modules, path, BIN, EXE));
  }
  return found;
}

const SOURCE = `
const out = [];
class Base { static made = 0; #secret = 1; field = 2; constructor() { Base.made++; } get secret() { return this.#secret; } set secret(v) { this.#secret = v; } #hidden() { return this.field; } read() { return this.#hidden() + this.#secret; } static { this.ready = true; } }
class Derived extends Base { read = () => super.read() * 10; static make(...args) { return new this(...args); } *items() { yield* [1, 2]; } async later() { return (await Promise.resolve(this)).read(); } }
const Named = class { ['computed' + 1]() { return new.target === undefined; } };
const derived = Derived.make();
derived.secret = 3;
out.push(derived.read(), Base.made, Base.ready, [...derived.items()].length, new Named().computed1());
const { a = 1, ...rest } = { b: 2, c: 3 };
let count = null;
count ??= a;
count ||= 5;
count &&= count + rest.b ** 2;
out.push(count, derived?.missing?.deep ?? 'none', \`t\${1}\`, /(?<year>\\d+)./s.exec('2024\\n').groups.year);
const closures = [];
for (let i = 0; i < 2; i++) closures.push(() => i);
out.push(closures.map((read) => read()).join('-'));
const plain = async (...list) => { try { for (const x of list) await x; throw 1; } catch { return list.length; } };
async function* stream() { yield 1; yield await Promise.resolve(2); }
(async () => {
  out.push(await derived.later(), await plain(1, 2, 3));
  for await (const x of stream()) out.push(x);
  console.log(out.join());
})();
`;

describe('the output for a React Native version', () => {
  let fixture: Awaited<ReturnType<typeof createFixture>>;
  beforeAll(async () => {
    fixture = await createFixture({ 'entry.js': SOURCE });
  });
  afterAll(() => fixture.cleanup());

  async function bundle(version: string, ...options: string[]) {
    const output = `out-${version}${options.join('')}.js`;
    const built = await runZntcInDir(fixture.dir, [
      '--bundle',
      'entry.js',
      `--rn-version=${version}`,
      ...options,
      '-o',
      output,
    ]);
    expect(built.exitCode, built.stderr).toBe(0);
    return output;
  }

  test.each(['0.70', '0.79', '0.83', '0.84', '0.89'])(
    '%s runs like the source',
    async (version) => {
      const expected = spawnSync('node', ['entry.js'], { cwd: fixture.dir, encoding: 'utf8' });
      expect(expected.stderr).toBe('');
      for (const options of [[], ['--minify']]) {
        const output = await bundle(version, ...options);
        const actual = spawnSync('node', [output], { cwd: fixture.dir, encoding: 'utf8' });
        expect(actual.stderr + actual.stdout).toBe(expected.stdout);
      }
    },
  );

  const compilers = [...installedCompilers()];
  test.skipIf(compilers.length === 0).each(compilers)(
    '%s is accepted by its hermesc',
    async (version, hermesc) => {
      for (const options of [[], ['--minify']]) {
        const output = await bundle(version, ...options);
        const compiled = spawnSync(
          hermesc,
          ['-emit-binary', '-O', '-w', '-out', `${output}.hbc`, output],
          { cwd: fixture.dir, encoding: 'utf8' },
        );
        expect(compiled.status, compiled.stderr).toBe(0);
      }
    },
  );
});
