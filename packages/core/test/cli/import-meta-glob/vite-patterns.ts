import {
  describe,
  test,
  expect,
  mkdtempSync,
  writeFileSync,
  rmSync,
  mkdirSync,
  tmpdir,
  join,
  runCli,
  runNodeEval,
} from '../helpers';

describe('CLI: import.meta.glob > Vite patterns', () => {
  test('Vite 라우트 패턴: lazy glob → 동적 라우트 맵', () => {
    // Vite에서 가장 흔한 패턴: pages 디렉토리의 모든 컴포넌트를 라우트로 등록
    const viteDir = mkdtempSync(join(tmpdir(), 'zntc-glob-vite-'));
    mkdirSync(join(viteDir, 'pages'), { recursive: true });
    writeFileSync(
      join(viteDir, 'pages', 'Home.tsx'),
      'export default function Home() { return "home"; }',
    );
    writeFileSync(
      join(viteDir, 'pages', 'About.tsx'),
      'export default function About() { return "about"; }',
    );
    writeFileSync(
      join(viteDir, 'pages', 'Contact.tsx'),
      'export default function Contact() { return "contact"; }',
    );
    writeFileSync(
      join(viteDir, 'router.ts'),
      [
        'const pages = import.meta.glob("./pages/*.tsx");',
        'const routes = Object.entries(pages).map(([path, loader]) => ({',
        '  path: path.replace("./pages/", "/").replace(".tsx", ""),',
        '  loader,',
        '}));',
        'Promise.all(routes.map(async (r) => r.path + "=" + (await r.loader()).default())).then((r) => console.log(r.join()));',
      ].join('\n'),
    );

    const { stdout, exitCode } = runCli(['--bundle', join(viteDir, 'router.ts')]);
    expect(exitCode).toBe(0);
    expect(runNodeEval(stdout).stdout.trim()).toBe('/About=about,/Contact=contact,/Home=home');

    rmSync(viteDir, { recursive: true, force: true });
  });

  test('Vite i18n 패턴: eager glob + import default', () => {
    // Vite 다국어: locale JSON을 eager + import default로 즉시 로드
    const i18nDir = mkdtempSync(join(tmpdir(), 'zntc-glob-i18n-'));
    mkdirSync(join(i18nDir, 'locales'), { recursive: true });
    writeFileSync(join(i18nDir, 'locales', 'en.ts'), 'export default { hello: "Hello" };');
    writeFileSync(join(i18nDir, 'locales', 'ko.ts'), 'export default { hello: "안녕" };');
    writeFileSync(
      join(i18nDir, 'i18n.ts'),
      'const messages = import.meta.glob("./locales/*.ts", { eager: true, import: "default" });\nconsole.log(JSON.stringify(messages));',
    );

    const { stdout, exitCode } = runCli(['--bundle', join(i18nDir, 'i18n.ts')]);
    expect(exitCode).toBe(0);
    expect(JSON.parse(runNodeEval(stdout).stdout)).toEqual({
      './locales/en.ts': { hello: 'Hello' },
      './locales/ko.ts': { hello: '안녕' },
    });

    rmSync(i18nDir, { recursive: true, force: true });
  });
});
