import { afterEach, beforeEach, describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { SourceMap } from 'node:module';
import { join } from 'node:path';
import { createFixture, runNode, runZntcInDir } from './helpers';

// A wrapped module is written one level deeper than its source. The text of its literals must
// stay the same.
const body = (name: string) => `function tag(strings, ...values) {
  return [strings.raw.join('|'), strings.join('|'), ...values];
}
const h = (type, props, ...children) => ({ type, props, children });
/** @license
 * ${name}
 */
const values = {
  plain: \`a
b
  c
\`,
  nested: \`x \${[1, 2].map((n) => \`
\${n}
  y\`)} z
\`,
  tagged: tag\`one
\${'mark-${name}'}
  \\\\ two\`,
  raw: String.raw\`\\\\n
\\\\t\`,
  continued: 'e\\
f',
  jsx: (
    <p>
      i
        j
      {\`k
l\`}
    </p>
  ),
};
`;

const files: Record<string, string> = {
  'common.jsx': `${body('common')}exports.values = values;\n`,
  'lazy.jsx': `${body('lazy')}export { values };\n`,
  'index.js': `import { values } from './common.jsx';
const show = (name, shown) => console.log(name + JSON.stringify(shown));
show('common', values);
import('./lazy.jsx').then((lazy) => show('lazy', lazy.values));
`,
};

// What these literals are in JavaScript.
const expected = (name: string) => ({
  plain: 'a\nb\n  c\n',
  nested: 'x \n1\n  y,\n2\n  y z\n',
  tagged: ['one\n|\n  \\\\ two', 'one\n|\n  \\ two', `mark-${name}`],
  raw: '\\\\n\n\\\\t',
  continued: 'ef',
  jsx: { type: 'p', props: null, children: ['i j', 'k\nl'] },
});

describe('multi-line literals of wrapped modules', () => {
  let dir: string;
  let cleanup: () => Promise<void>;
  beforeEach(async () => {
    ({ dir, cleanup } = await createFixture({ ...files, 'out/package.json': '{"type":"module"}' }));
  });
  afterEach(() => cleanup());

  const single = ['--format=esm', '-o', 'out/index.js'];
  const outputs: Record<string, string[]> = {
    'one file': single,
    'for development': ['--dev', '--inline-dynamic-imports', ...single],
    'for ES5': ['--target=es5', ...single],
    minified: ['--minify', ...single],
    chunks: ['--format=esm', '--splitting', '--outdir', 'out'],
    'one file per module': ['--format=esm', '--preserve-modules', '--outdir', 'out'],
  };
  for (const [name, args] of Object.entries(outputs)) {
    for (const newline of ['\n', '\r\n']) {
      test(`${name}, ${newline === '\n' ? 'LF' : 'CRLF'}`, async () => {
        for (const file of Object.keys(files))
          writeFileSync(join(dir, file), files[file].replaceAll('\n', newline));
        const build = await runZntcInDir(dir, [
          '--bundle',
          'index.js',
          '--platform=node',
          '--jsx=classic',
          '--jsx-factory=h',
          '--sourcemap',
          ...args,
        ]);
        expect(build.exitCode, build.stderr).toBe(0);
        const { stdout } = await runNode(join(dir, 'out/index.js'));
        const shown = Object.fromEntries(
          stdout
            .trim()
            .split('\n')
            .map((line) => [
              line.slice(0, line.indexOf('{')),
              JSON.parse(line.slice(line.indexOf('{'))),
            ]),
        );
        expect(shown).toEqual({ common: expected('common'), lazy: expected('lazy') });

        // The places behind the literals are still found.
        let found = 0;
        for (const file of readdirSync(join(dir, 'out')).filter((file) => file.endsWith('.js'))) {
          const map = new SourceMap(
            JSON.parse(readFileSync(join(dir, 'out', `${file}.map`), 'utf8')),
          );
          const lines = readFileSync(join(dir, 'out', file), 'utf8').split('\n');
          for (const [line, code] of lines.entries()) {
            for (const mark of code.matchAll(/(["'])mark-(\w+)\1/g)) {
              const { originalSource, originalLine, originalColumn } = map.findEntry(
                line,
                mark.index,
              );
              expect(originalSource).toEndWith(`${mark[2]}.jsx`);
              const source = files[`${mark[2]}.jsx`].split('\n')[originalLine];
              expect(source.slice(originalColumn)).toStartWith(`'mark-${mark[2]}'`);
              found++;
            }
          }
        }
        expect(found).toBe(2);
      });
    }
  }

  test('the wrapped code stays indented', async () => {
    const build = await runZntcInDir(dir, [
      '--bundle',
      'index.js',
      '--jsx=classic',
      '--jsx-factory=h',
      ...single,
    ]);
    expect(build.exitCode, build.stderr).toBe(0);
    const code = readFileSync(join(dir, 'out/index.js'), 'utf8');
    expect(code).toContain('{\n\t\treturn [strings.raw.join("|"), ');
    expect(code).toContain('\n\tconst h = ');
    expect(code).toContain('\n\texports.values = values;');
    expect(code).toContain('\n\tvalues$1 = { plain: `a\nb\n  c\n`, nested:');
    expect(code).toContain('/** @license\n * common\n */');
  });
});
