import { describe, expect, test } from 'bun:test';
import { spawnSync } from 'bun';
import { join } from 'node:path';
import { createFixture, runZntc } from './helpers';

const packages: Record<string, { json: object; file: string }> = {
  plain: { json: { main: 'lib' }, file: 'lib/index.js' },
  dotted: { json: { main: './lib' }, file: 'lib/index.js' },
  slash: { json: { main: 'lib/' }, file: 'lib/index.js' },
};

/** "main": "lib" means lib/index.js, unless there is a file called lib. */
describe('a package whose main is a folder', () => {
  const files: Record<string, string> = { 'package.json': '{"type":"commonjs"}' };
  for (const [name, { json, file }] of Object.entries(packages)) {
    files[`node_modules/${name}/package.json`] = JSON.stringify({ name, ...json });
    files[`node_modules/${name}/${file}`] = `module.exports = require('./text').${name};`;
    files[`node_modules/${name}/lib/text.js`] = `exports.${name} = '${name}';`;
    // It is no package of its own, so this counts for nothing.
    files[`node_modules/${name}/lib/package.json`] = '{"main":"text.js"}';
  }
  const names = Object.keys(packages);
  files['entry.js'] = [
    ...names.map((name) => `import ${name} from '${name}';`),
    `console.log([${names}].join(), [${names.map((name) => `require('${name}')`)}].join());`,
  ].join('\n');

  const forms: Record<string, string[]> = {
    browser: ['--platform=browser'],
    node: ['--platform=node'],
    'react-native': ['--platform=react-native'],
    'preserved modules': ['--platform=node', '--format=cjs', '--preserve-modules'],
  };
  for (const [form, flags] of Object.entries(forms)) {
    test(form, async () => {
      const { dir, cleanup } = await createFixture(files);
      try {
        const out = join(dir, 'out');
        const target =
          form === 'preserved modules'
            ? ['--outdir', out, `--preserve-modules-root=${dir}`]
            : ['-o', join(out, 'entry.js')];
        const built = await runZntc(['--bundle', join(dir, 'entry.js'), ...target, ...flags]);
        expect(built.stderr).not.toContain('Cannot resolve');
        expect(built.exitCode).toBe(0);
        const { stdout, stderr } = spawnSync(['node', join(out, 'entry.js')]);
        const text = names.join();
        expect(stdout.toString().trim(), stderr.toString()).toBe(`${text} ${text}`);
      } finally {
        await cleanup();
      }
    });
  }
});
