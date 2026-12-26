import { describe, test, expect } from 'bun:test';
import { bundleAndRun } from './helpers';

// Only a declaration of a single name was dropped when nobody used it. `var p, q;` stayed.

const cases: Record<string, [code: string, output: string, gone: RegExp]> = {
  'names without a value': ['var gone1, gone2; return 1;', '1', /gone/],
  'names with values': ["let gone1 = 1, gone2 = 'a', gone3 = [2]; return 1;", '1', /gone/],
  'one of several': ['var gone1 = 1, kept = arg + 1, gone2; return kept;', '6', /gone/],
  'one that only the next one uses': [
    'const gone1 = 1, gone2 = () => gone1, kept = arg; return kept;',
    '5',
    /gone/,
  ],
  'a call stays': [
    'let calls = 0; const f = () => ++calls; var gone, result = f(), other = f(); return calls;',
    '2',
    /gone/,
  ],
  'a dead branch': ['if (false) { var gone1 = f(); var gone2 = g(); } return 1;', '1', /gone/],
  'a loop keeps its variables': [
    'let sum = 0; for (var i = 0, unused = 7; i < 3; i++) sum += i; return sum;',
    '3',
    /never there/,
  ],
  'a name that eval may read': [
    "var seen = 3, other = 4; return eval('seen + other');",
    '7',
    /never there/,
  ],
  'a parameter that is declared again': [
    'var arg = 2, gone; return arguments[0];',
    '2',
    /never there/,
  ],
};

describe('unused names in declarations of several', () => {
  for (const args of [[], ['--target=es5'], ['--platform=react-native']])
    for (const [name, [code, output, gone]] of Object.entries(cases)) {
      test(`${name} ${args}`, async () => {
        const main = `function run(arg) { ${code} }\nconsole.log(run(5));`;
        const flags = ['--minify-syntax', '--platform=node', '--format=cjs', ...args];
        const { runOutput, runStderr, bundleOutput, cleanup } = await bundleAndRun(
          { 'main.cjs': main },
          'main.cjs',
          flags,
        );
        try {
          expect(runStderr).toBe('');
          expect(runOutput.trim()).toBe(output);
          expect(bundleOutput).not.toMatch(gone);
        } finally {
          await cleanup();
        }
      });
    }
});
