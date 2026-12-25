import { describe, expect, test } from '../helpers';
import { withDevApp } from './dev-app';

const FILES = {
  'index.html': '<!doctype html><script type="module" src="/src/main.js"></script>',
  'src/main.js': 'console.log("MAIN");',
  'src/old.json': '{}',
};

describe('CLI: Vite-style app builder > dev HMR > new files', () => {
  test('a new file does not reload the page, and importing it is an update', async () => {
    await withDevApp(FILES, async (app) => {
      const types = await app.editTypes((n) => {
        app.put(`src/new${n}.json`, '{"text":"NEW"}');
        // Long enough for the server to notice the file by itself.
        const code = `import data from './new${n}.json'; console.log(data.text);`;
        setTimeout(() => app.put('src/main.js', code), 400);
      }, 'update');
      expect(types).toEqual(['update-start', 'update']);
      // The page may have used a file that was there already.
      const old = (n: number) => app.put('src/old.json', `{"n":${n}}`);
      expect(await app.edit(old, 'full-reload')).toBeDefined();
      expect(await app.get('/bundle.js')).toContain('NEW');
    });
  }, 20000);
});
