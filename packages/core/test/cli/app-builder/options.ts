import { FLAG_REGISTRY } from '../../../bin/cli-flags.mjs';
import { DEVELOPMENT_OPTIONS } from '../../../src/page-options';
import { KNOWN_CONFIG_KEYS } from '../../../src/typo-suggest';
import { describe, expect, test } from './helpers';
import { type Outcome, PROBES, REFUSED } from './options/probes';
import { type By, run } from './options/run';

// Every option that the command line or the config knows either shows in what `zntc build` and
// `zntc dev` make of a page, or is refused with a reason. A new one fails here until it has a probe.
describe('CLI: Vite-style app builder > options', () => {
  type Spec = { flag: string; target: string; only?: string[]; kind: string };
  const flags = FLAG_REGISTRY as unknown as Spec[];

  /** No probe can see these. */
  const INVISIBLE: Record<string, string> = {
    allowOverwrite: 'covered in styles/build-collision',
    coreJs: 'only another version of the same polyfills',
    jobs: 'only the time changes',
    mf: 'covered by the tests of Module Federation',
    charsetUtf8: 'it is the default, and wins over asciiOnly',
    server: 'covered in dev-server',
    extends: 'covered in cli/config',
    // Configs of React Native, and what only other commands know.
    codegenTransform: 'React Native',
    preserveSafePlugins: 'React Native',
    root: 'React Native',
    projectRoot: 'React Native',
    entry: 'React Native',
    dev: 'React Native',
    outDir: 'React Native',
    bundler: 'React Native',
    resolver: 'React Native',
    transformer: 'React Native',
    serializer: 'React Native',
    symbolicator: 'React Native',
    stopAfter: 'zntc <file>',
    tokenizeFormat: 'zntc <file>',
  };
  /** Flags that are about the command itself or its page. */
  const COVERED = [
    'help',
    'version',
    'noConfig',
    'color',
    'clean',
    'configPath',
    'mode',
    'workspaceConfig',
    'workspace',
    'envDir',
    'envPrefixes',
    'entryHtml',
    'publicDir',
    'base',
    'pluginPaths',
    'project',
    'runtimeTargetQueries',
  ];

  test('every option of the config has a probe, or a reason', () => {
    const known = new Set([
      ...Object.keys(PROBES),
      ...Object.keys(REFUSED),
      ...Object.keys(INVISIBLE),
      ...DEVELOPMENT_OPTIONS,
    ]);
    expect(KNOWN_CONFIG_KEYS.filter((name) => !known.has(name))).toEqual([]);
  });

  test('every flag has a probe, a reason, or belongs to other commands', () => {
    const known = new Set([
      ...Object.keys(PROBES),
      ...Object.keys(REFUSED),
      ...Object.keys(INVISIBLE),
      ...COVERED,
    ]);
    const open = flags.filter(({ only, target }) => !only?.length && !known.has(target));
    expect(open.map(({ flag }) => flag)).toEqual([]);
  });

  for (const command of ['build', 'dev'] as const) {
    for (const [name, probe] of Object.entries(PROBES)) {
      if (command === 'dev' && probe.notInDev) continue;
      test.concurrent(`zntc ${command} obeys ${name}`, async () => {
        const ways: By[] = ['nothing'];
        if (probe.flag) ways.push('flag');
        if ('config' in probe || probe.code) ways.push('config');
        const outcomes = await Promise.all(ways.map((by) => run(command, name, probe, by)));
        const shown = outcomes.map((outcome, i) => [ways[i], probe.shows(outcome)]);
        expect(shown, describeAll(outcomes)).toEqual(ways.map((by) => [by, by !== 'nothing']));
      }, 180_000);
    }

    for (const [name, { flag, config }] of Object.entries(REFUSED)) {
      test.concurrent(`zntc ${command} decides ${name} itself and says why`, async () => {
        const probe = { flag, config, shows: () => true };
        if (flag) {
          const refused = await run(command, name, probe, 'flag');
          expect(refused.stderr).toContain(`'${name}' cannot be set for an HTML page: `);
          expect(refused.names).toEqual([]);
        }
        // One config serves several commands.
        const warned = await run(command, name, probe, 'config');
        const message = `warning: '${name}' of the config has no effect on an HTML page: `;
        expect(warned.stderr.split(message), describeAll([warned])).toHaveLength(2);
        expect(warned.js, describeAll([warned])).toContain('MAIN');
      }, 180_000);
    }

    const foreign = flags.filter(({ only }) => only && !only.includes(`zntc ${command}`));
    test.concurrent(`zntc ${command} refuses flags of other commands`, async () => {
      const given = (spec: Spec) => {
        if (spec.kind === 'bool') return [spec.flag];
        if (spec.kind === 'int') return [`${spec.flag}=1`];
        if (spec.kind === 'key-value') return [`${spec.flag}:a=b`];
        if (spec.kind === 'ns-array') return [`${spec.flag}:a`];
        const pair = (spec as { forms?: string[] }).forms?.includes('equal') === false;
        return pair ? [spec.flag, 'a'] : [`${spec.flag}=a`];
      };
      const flag = foreign.filter(({ target }) => target !== 'test262').flatMap(given);
      const outcome = await run(command, 'foreign', { flag, shows: () => true }, 'flag');
      for (const spec of foreign) {
        if (spec.target === 'test262') continue;
        expect(outcome.stderr).toContain(
          `${spec.flag} has no effect on 'zntc ${command}', only on `,
        );
      }
      expect(outcome.names).toEqual([]);
    }, 180_000);
  }

  const describeAll = (outcomes: Outcome[]) =>
    outcomes
      .map(({ js, stderr, names }) => `${names.join(' ')}\n${stderr}\n${js.slice(-600)}`)
      .join('\n---\n');
});
