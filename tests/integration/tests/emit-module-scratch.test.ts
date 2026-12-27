import { expect, test } from 'bun:test';
import { mkdirSync, readdirSync, readFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { join } from 'node:path';
import { createFixture, runNode, runZntc } from './helpers';

for (const split of [false, true]) {
  test(`worker scratch preserves each module's code and source map (splitting ${split})`, async () => {
    const files: Record<string, string> = { 'package.json': '{"type":"module"}' };
    const ids = Array.from({ length: 48 }, (_, i) => i);
    const filename = (i: number) => `mod${i}.${i % 5 === 0 ? 'cjs' : 'js'}`;
    for (const i of ids) {
      const prefix = i % 5 === 0 ? 'module.exports =' : 'export default';
      files[filename(i)] = `${prefix} function token${i}(x) {\nreturn [x, "marker-${i}"];\n}`;
    }
    const group = (members: number[]) => `
      ${members.map((i) => `import f${i} from './${filename(i)}';`).join('\n')}
      console.log(JSON.stringify([${members.map((i) => `f${i}(${i})`).join(',')}]));
    `;
    files['index.js'] = split ? group(ids.slice(0, 24)) + "import('./lazy.js');" : group(ids);
    files['lazy.js'] = group(ids.slice(24));
    const { dir, cleanup } = await createFixture(files);
    try {
      const input = join(dir, 'index.js');
      const out = join(dir, 'out');
      mkdirSync(out);
      const built = await runZntc([
        input,
        '--bundle',
        '--minify',
        '--sourcemap',
        '--format=esm',
        '--platform=browser',
        '--target=es2022',
        '--jobs=2',
        ...(split ? ['--splitting', '--outdir', out] : ['-o', join(out, 'index.js')]),
      ]);
      expect(built.exitCode, built.stderr).toBe(0);
      const native = await runNode(input);
      const ran = await runNode(join(out, 'index.js'));
      expect(native.stderr).toBe('');
      expect(ran.stderr).toBe('');
      expect(ran.stdout).toBe(native.stdout);
      const seen: number[] = [];
      for (const file of readdirSync(out).filter((file) => file.endsWith('.js'))) {
        const code = readFileSync(join(out, file), 'utf8');
        const payload = JSON.parse(readFileSync(join(out, file + '.map'), 'utf8'));
        const map = new SourceMap(payload);
        for (const [line, text] of code.split('\n').entries()) {
          for (const match of text.matchAll(/"marker-(\d+)"/g)) {
            const id = Number(match[1]);
            const entry = map.findEntry(line, match.index);
            if (!('originalSource' in entry))
              throw new Error(`Missing source map entry for ${match[0]}`);
            expect(entry.originalSource).toEndWith(filename(id));
            const source = payload.sources.findIndex((name: string) => name.endsWith(filename(id)));
            expect(payload.sourcesContent[source]).toBe(files[filename(id)]);
            expect(
              files[filename(id)].split('\n')[entry.originalLine].slice(entry.originalColumn),
            ).toStartWith(match[0]);
            seen.push(id);
          }
        }
      }
      expect(seen.sort((a, b) => a - b)).toEqual(ids);
    } finally {
      await cleanup();
    }
  });
}
