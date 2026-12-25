import {
  expect,
  existsSync,
  join,
  mkdirSync,
  mkdtempSync,
  readEvents,
  readFileSync,
  rmSync,
  runCli,
  spawnWatchJson,
  stopSpawnedProcess,
  test,
  tmpdir,
  unlinkSync,
  waitForEvent,
  writeFileSync,
} from '../../helpers';

const entry = 'src/entry.js';
function fixture() {
  const dir = mkdtempSync(join(tmpdir(), 'zntc-cli-inputs-'));
  mkdirSync(join(dir, 'src'));
  mkdirSync(join(dir, 'shared'));
  writeFileSync(join(dir, entry), 'console.log("ENTRY");');
  return dir;
}

async function watching(
  dir: string,
  args: string[],
  verify: (
    ready: (n: number) => Promise<void>,
    events: () => ReturnType<typeof readEvents>,
  ) => Promise<void>,
) {
  const log = join(dir, 'events');
  const errors = join(dir, 'errors');
  const proc = spawnWatchJson(['--bundle', join(dir, entry), ...args], dir, log, errors);
  const events = () => readEvents(log);
  const ready = (n: number) =>
    waitForEvent(
      log,
      (e) => e.type === 'ready' && events().filter((e) => e.type === 'ready').length >= n,
      6000,
      errors,
    );
  try {
    await ready(1);
    await verify(ready, events);
  } finally {
    await stopSpawnedProcess(proc);
    rmSync(dir, { recursive: true, force: true });
  }
}

for (const workspace of ['none', 'path', 'inline']) {
  test('protect nested config extends before writing or cleaning, workspace=' + workspace, () => {
    const dir = fixture();
    try {
      if (workspace === 'path') {
        writeFileSync(join(dir, 'zntc.workspace.json'), '["./src"]');
        writeFileSync(join(dir, 'src/package.json'), '{"name":"app"}');
      }
      const config = join(dir, workspace === 'path' ? 'src' : '', 'zntc.config.json');
      if (workspace === 'inline') {
        writeFileSync(join(dir, 'zntc.workspace.json'), '[{"name":"app","extends":"./mid.json"}]');
      } else {
        writeFileSync(
          config,
          JSON.stringify({ extends: (workspace === 'path' ? '../' : './') + 'mid.json' }),
        );
      }
      writeFileSync(join(dir, 'mid.json'), '{"extends":["./shared/base.json"]}');
      const base = join(dir, 'shared/base.json');
      const contents = '{"banner":"/*from-base*/"}';
      writeFileSync(base, contents);
      const build = (...args: string[]) =>
        runCli(['--bundle', join(dir, entry), ...args], { cwd: dir });
      const output = join(dir, 'control.js');
      expect(build('--outfile', output).exitCode).toBe(0);
      expect(readFileSync(output, 'utf8')).toContain('from-base');
      expect(build('--outfile', base).exitCode).not.toBe(0);
      expect(readFileSync(base, 'utf8')).toBe(contents);
      expect(build('--outdir', join(dir, 'shared'), '--clean').exitCode).not.toBe(0);
      expect(readFileSync(base, 'utf8')).toBe(contents);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
}

for (const [name, args] of [
  ['zntc.config.ts', []],
  ['zntc.config.mjs', []],
  ['plugin.mjs', ['--plugin', 'plugin.mjs']],
] as const) {
  // `label.mjs` is reached through another module, `rules.json` by the config itself.
  const modules = (dir: string) => {
    writeFileSync(
      join(dir, name),
      `import { label } from './shared/names.mjs';
       import rules from './rules.json' with { type: 'json' };
       const banner = '/*' + label + rules.suffix + '*/';
       export default ${
         args.length
           ? "{ name: 'p', setup(b) { b.onLoad({ filter: /entry[.]js$/ }, () => ({ contents: 'console.log(\"' + banner + '\")', loader: 'js' })) } }"
           : '{ banner }'
       };`,
    );
    writeFileSync(join(dir, 'shared/names.mjs'), "export { label } from './label.mjs';");
    writeFileSync(join(dir, 'shared/label.mjs'), "export const label = 'before';");
    writeFileSync(join(dir, 'rules.json'), '{"suffix":"-1"}');
  };

  test('modules imported by ' + name + ' are never written over', () => {
    const dir = fixture();
    try {
      modules(dir);
      const build = (...more: string[]) =>
        runCli(['--bundle', join(dir, entry), ...args, ...more], { cwd: dir });
      expect(build('--outfile', 'control.js').exitCode).toBe(0);
      expect(readFileSync(join(dir, 'control.js'), 'utf8')).toContain('before-1');
      for (const input of ['shared/names.mjs', 'shared/label.mjs', 'rules.json']) {
        const contents = readFileSync(join(dir, input), 'utf8');
        expect(build('--outfile', input).exitCode).not.toBe(0);
        expect(build('--outdir', join(dir, input, '..'), '--clean').exitCode).not.toBe(0);
        expect(readFileSync(join(dir, input), 'utf8')).toBe(contents);
      }
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test(
    'watch follows modules imported by ' + name,
    async () => {
      const dir = fixture();
      modules(dir);
      const output = () => readFileSync(join(dir, 'bundle.js'), 'utf8');
      await watching(dir, [...args, '--outfile', 'bundle.js'], async (ready) => {
        expect(output()).toContain('before-1');
        writeFileSync(join(dir, 'shared/label.mjs'), "export const label = 'after';");
        await ready(2);
        expect(output()).toContain('after-1');
        writeFileSync(join(dir, 'rules.json'), '{"suffix":"-2"}');
        await ready(3);
        expect(output()).toContain('after-2');
      });
    },
    20000,
  );
}

for (const name of ['.env', 'zntc.config.json', 'zntc.config.development.json']) {
  test(
    'watch refuses to create its own discovery input ' + name,
    async () => {
      const dir = fixture();
      await watching(dir, ['--outfile', name], async (_, events) => {
        expect(events()[0]).toMatchObject({
          type: 'rebuild',
          success: false,
          error: expect.stringContaining('overwrite input'),
        });
        expect(existsSync(join(dir, name))).toBe(false);
      });
    },
    10000,
  );
}

test('watch follows the active config chain and cleans only once', async () => {
  const dir = fixture();
  const config = join(dir, 'zntc.config.json');
  const mode = join(dir, 'zntc.config.development.json');
  const base = join(dir, 'shared/base.json');
  const priority = join(dir, 'zntc.config.mjs');
  const banner = (text: string) => JSON.stringify({ banner: '/*' + text + '*/' });
  const output = () => readFileSync(join(dir, 'dist/bundle.js'), 'utf8');
  mkdirSync(join(dir, 'dist'));
  const sentinel = join(dir, 'dist/keep');
  writeFileSync(sentinel, 'old');
  await watching(
    dir,
    [
      '--outdir',
      'dist',
      '--clean',
      '--watch-folder=.',
      '--watch-include=**/zntc.config*.json',
      '--watch-include=**/zntc.config*.mjs',
    ],
    async (ready, events) => {
      expect(existsSync(sentinel)).toBe(false);
      writeFileSync(sentinel, 'keep');
      writeFileSync(join(dir, 'src/.env'), 'VITE_UNUSED=1');
      writeFileSync(base, banner('before'));
      await Bun.sleep(450);
      expect(events()).toHaveLength(2);
      writeFileSync(config, '{"extends":"./shared/base.json"}');
      await ready(2);
      expect(output()).toContain('before');
      writeFileSync(base, banner('after'));
      await ready(3);
      expect(output()).toContain('after');
      writeFileSync(mode, banner('mode'));
      await ready(4);
      expect(output()).toContain('mode');
      unlinkSync(mode);
      await ready(5);
      expect(output()).toContain('after');
      writeFileSync(priority, 'export default { banner: "/*higher-priority*/" }');
      await ready(6);
      expect(output()).toContain('higher-priority');
      writeFileSync(base, banner('stale'));
      await Bun.sleep(450);
      expect(events().filter((e) => e.type === 'restart')).toHaveLength(5);
      expect(events().filter((e) => e.type === 'rebuild')).toHaveLength(6);
      expect(readFileSync(sentinel, 'utf8')).toBe('keep');
    },
  );
}, 30000);

test('watch loads a newly created env directory and the new plugin implementation', async () => {
  const dir = fixture();
  const plugin = join(dir, 'plugin.mjs');
  const update = (n: number) =>
    writeFileSync(
      plugin,
      "export default { name:'load',setup(b){b.onLoad({filter:/entry[.]js$/},()=>({contents:'console.log(" +
        n +
        ")',loader:'js'}))} }",
    );
  update(12345);
  writeFileSync(
    join(dir, 'custom.mjs'),
    "export default ({env}) => ({banner: '/*'+env.VITE_LABEL+'*/'})",
  );
  const output = () => readFileSync(join(dir, 'bundle.js'), 'utf8');
  await watching(
    dir,
    [
      '--config',
      'custom.mjs',
      '--env-dir',
      'future',
      '--plugin',
      plugin,
      '--outfile',
      'bundle.js',
      '--project',
      'tsconfig.json',
      '--tsconfig-raw={}',
    ],
    async (ready, events) => {
      expect(output()).toContain('12345');
      writeFileSync(join(dir, 'zntc.config.json'), '{}');
      writeFileSync(join(dir, 'tsconfig.json'), '{}');
      await Bun.sleep(450);
      expect(events()).toHaveLength(2);
      mkdirSync(join(dir, 'future'));
      writeFileSync(join(dir, 'future/.env'), 'VITE_LABEL=envChanged');
      await ready(2);
      expect(output()).toContain('envChanged');
      update(67890);
      await ready(3);
      expect(output()).toContain('67890');
      expect(events().filter((e) => e.type === 'rebuild')).toHaveLength(3);
    },
  );
}, 20000);

test('workspace watch recovers after an inherited config disappears without cleaning again', async () => {
  const dir = fixture();
  const base = join(dir, 'shared/base.json');
  const out = join(dir, 'dist');
  writeFileSync(join(dir, 'zntc.workspace.json'), '["./src"]');
  writeFileSync(join(dir, 'src/package.json'), '{"name":"app"}');
  writeFileSync(join(dir, 'src/zntc.config.json'), '{"extends":"../shared/base.json"}');
  writeFileSync(base, '{"banner":"/*last-good*/"}');
  const read = () => readFileSync(join(out, 'bundle.js'), 'utf8');
  await watching(dir, ['--outdir', out, '--clean'], async (ready, events) => {
    expect(read()).toContain('last-good');
    const sentinel = join(out, 'keep');
    writeFileSync(sentinel, 'KEEP');
    unlinkSync(base);
    await waitForEvent(
      join(dir, 'events'),
      (e) => e.type === 'rebuild' && e.success === false,
      5000,
      join(dir, 'errors'),
    );
    expect(read()).toContain('last-good');
    writeFileSync(base, '{"banner":"/*recovered*/"}');
    await ready(2);
    expect(read()).toContain('recovered');
    expect(readFileSync(sentinel, 'utf8')).toBe('KEEP');
    expect(events().filter((e) => e.type === 'restart')).toHaveLength(2);
  });
}, 20000);
