import { expect, test } from 'bun:test';
import { join } from 'node:path';
import { createRNFixture, runNode, runZntcInDir } from './helpers';

// Metro hands an error of an entry to ErrorUtils, and the app shows its error screen. Both command
// lines have to do the same.
test.each(['zig', 'js'] as const)(
  'an error in a React Native entry reaches ErrorUtils (%s)',
  async (bin) => {
    const { dir, cleanup } = await createRNFixture({
      'package.json': '{}',
      'index.js': "import './part.js'; console.log('not reached');",
      'part.js': "throw new Error('from the entry');",
      'run.cjs': `globalThis.ErrorUtils = { reportFatalError: (error) => console.log('reported:', error.message) };
      require('./out.js');`,
    });
    try {
      const args = ['--bundle', 'index.js', '--platform=react-native', '-o', 'out.js'];
      const built = await runZntcInDir(dir, args, { bin });
      expect(built.exitCode, built.stderr).toBe(0);
      expect((await runNode(join(dir, 'run.cjs'))).stdout).toBe('reported: from the entry');
    } finally {
      await cleanup();
    }
  },
);

test.each(['esm', 'cjs', 'iife'])(
  'the guard of a split React Native bundle (%s)',
  async (format) => {
    const { dir, cleanup } = await createRNFixture({
      'package.json': format === 'esm' ? '{ "type": "module" }' : '{}',
      'index.js': "import { shared } from './shared.js'; console.log('index', shared());",
      'second.js':
        "import { shared } from './shared.js'; import './broken.js'; console.log(shared());",
      'broken.js': "throw new Error('from the entry');",
      'shared.js': "import { dep } from './dep.js'; export const shared = () => dep + ' shared';",
      'dep.js': "export const dep = 'dep';",
      'zntc.config.json': JSON.stringify({
        manualChunks: [
          { name: 'shared', patterns: ['shared.js'] },
          { name: 'dep', patterns: ['dep.js'] },
        ],
      }),
      'errors.js':
        "globalThis.ErrorUtils = { reportFatalError: (error) => console.log('reported:', error.message) };",
    });
    try {
      const args = ['--bundle', 'index.js', 'second.js', '--splitting', '--platform=react-native'];
      const built = await runZntcInDir(dir, [...args, `--format=${format}`, '--outdir', 'out']);
      expect(built.exitCode, built.stderr).toBe(0);
      // The chunks of an iife are script files, which the page loads in order.
      const chunks = [...new Bun.Glob('*.js').scanSync(join(dir, 'out'))].filter(
        (file) => !/^(index|second)\.js$/.test(file),
      );
      for (const [entry, shown] of [
        ['index', 'index dep shared'],
        ['second', 'reported: from the entry'],
      ]) {
        const files = [
          './errors.js',
          ...(format === 'iife' ? chunks : []).map((file) => `./out/${file}`),
          `./out/${entry}.js`,
        ];
        const load = files.map((file) =>
          format === 'esm' ? `import '${file}';` : `require('${file}');`,
        );
        await Bun.write(join(dir, `run-${entry}.js`), load.join('\n'));
        expect((await runNode(join(dir, `run-${entry}.js`))).stdout, entry).toBe(shown);
      }
    } finally {
      await cleanup();
    }
  },
);
