import { mkdirSync } from 'node:fs';

import {
  describe,
  expect,
  join,
  mkdtempSync,
  rmSync,
  test,
  tmpdir,
  watch,
  writeFileSync,
} from '../helpers';

describe('watch() > rebuild updates > files created after their import', () => {
  // The import names the file without its extension, below a missing directory.
  test('a failed import is retried when a file that satisfies it appears', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-watch-missing-'));
    let handle: ReturnType<typeof watch> | undefined;
    try {
      writeFileSync(join(dir, 'main.ts'), 'import { v } from "./new/late"; console.log(v);');
      const { promise: ready, resolve: onReady } = Promise.withResolvers<void>();
      const { promise: repaired, resolve: onRepaired } = Promise.withResolvers<void>();
      handle = watch({
        entryPoints: [join(dir, 'main.ts')],
        outdir: join(dir, 'out'),
        onReady: () => onReady(),
        onRebuild(event) {
          if (event.success && !event.errors?.length) onRepaired();
        },
      });
      await ready;
      await new Promise((r) => setTimeout(r, 100));
      mkdirSync(join(dir, 'new'));
      writeFileSync(join(dir, 'new/late.ts'), 'export const v = "ARRIVED";');
      await repaired;
      expect(await Bun.file(join(dir, 'out/bundle.js')).text()).toContain('ARRIVED');
    } finally {
      handle?.stop();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 10000);
});
