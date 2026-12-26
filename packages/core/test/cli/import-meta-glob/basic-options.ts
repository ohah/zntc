import {
  describe,
  test,
  expect,
  beforeAll,
  afterAll,
  mkdtempSync,
  writeFileSync,
  rmSync,
  mkdirSync,
  tmpdir,
  join,
  runCli,
  runNodeEval,
} from '../helpers';

describe('CLI: import.meta.glob > basic options', () => {
  let dir: string;

  beforeAll(() => {
    dir = mkdtempSync(join(tmpdir(), 'zntc-cli-glob-'));
    mkdirSync(join(dir, 'modules'), { recursive: true });
    writeFileSync(join(dir, 'modules', 'a.ts'), 'export const setup = () => "a";');
    writeFileSync(join(dir, 'modules', 'b.ts'), 'export const setup = () => "b";');
  });

  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  /** 번들이 원본 파일 없이 혼자 실행되는지까지 본다. */
  function run(name: string, source: string) {
    writeFileSync(join(dir, name), source);
    const { stdout, exitCode } = runCli(['--bundle', join(dir, name)]);
    expect(exitCode).toBe(0);
    expect(stdout).not.toContain('import(');
    return runNodeEval(stdout).stdout.trim();
  }

  test('lazy (default): 호출할 때 모듈을 준다', () => {
    const source = `
      const m = import.meta.glob("./modules/*.ts");
      Promise.all(Object.entries(m).map(async ([k, load]) => k + (await load()).setup())).then((r) => console.log(r.join()));`;
    expect(run('lazy.ts', source)).toBe('./modules/a.tsa,./modules/b.tsb');
  });

  test('eager: 값이 모듈이다', () => {
    const source = `
      const m = import.meta.glob("./modules/*.ts", { eager: true });
      console.log(Object.entries(m).map(([k, mod]) => k + mod.setup()).join());`;
    expect(run('eager.ts', source)).toBe('./modules/a.tsa,./modules/b.tsb');
  });

  test('import: 고른 export 를 준다', () => {
    const source = `
      const m = import.meta.glob("./modules/*.ts", { import: "setup" });
      Promise.all(Object.values(m).map(async (load) => (await load())())).then((r) => console.log(r.join()));`;
    expect(run('named.ts', source)).toBe('a,b');
  });

  test('eager + import: 값이 고른 export 다', () => {
    const source = `
      const m = import.meta.glob("./modules/*.ts", { eager: true, import: "setup" });
      console.log(Object.values(m).map((setup) => setup()).join());`;
    expect(run('eager-named.ts', source)).toBe('a,b');
  });
});
