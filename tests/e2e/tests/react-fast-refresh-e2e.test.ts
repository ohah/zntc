import { test, expect } from '@playwright/test';
import { spawn, type ChildProcess } from 'node:child_process';
import { mkdtemp, rm, writeFile, mkdir } from 'node:fs/promises';
import { writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { waitForServer } from '@zntc/test-helpers';
import { PORTS } from './ports';

// React Fast Refresh (web native `zntc dev`) — RFC_LAZY_DEV_MODULE_HMR §5 수용 기준의
// 메인-번들 버전. 컴포넌트 파일 편집 → (a) 변경 반영 (b) **페이지 리로드 없이**(window
// marker 생존) (c) **컴포넌트 state 보존**(카운터 값 유지). dev 서버가 react-refresh 런타임
// preamble 을 앱보다 먼저 주입(injectIntoGlobalHook)하고, 번들러가 컴포넌트에 $RefreshReg$ +
// `__zntc_make_hot(id).accept(boundary)` 를 emit 한 뒤, watch rebuild → module update broadcast
// → __zntc_apply_update → performReactRefresh 로 state 를 보존한 채 재렌더한다.
//
// fixture 는 tests/e2e 하위에 만들어 react/react-dom/react-refresh 가 tests/e2e/node_modules
// 로 resolve 되게 한다(tmp /tmp 면 resolve 실패).

const ZNTC_JS_CLI = resolve(__dirname, '../../../packages/core/bin/zntc.mjs');
const PORT = PORTS.REACT_FAST_REFRESH;

// automatic JSX(`--jsx=automatic-dev`, React import 불요) — `zntc dev` 의 실 사용 형태.
// 다중모듈 jsx-runtime helper(_jsxDEV) 바인딩까지 end-to-end 로 가드(dev wrap-all 의 helper
// hoist canonical-name 회귀 = napi-dev-jsx-binding.test.ts 의 브라우저 버전).
const APP_V1 =
  "import { useState } from 'react';\n" +
  "import { Title } from './Title';\n" +
  "import { Label } from './Label';\n" +
  'export function App() {\n' +
  '  const [n, setN] = useState(0);\n' +
  '  return (\n' +
  '    <div>\n' +
  '      <Title />\n' +
  '      <Label />\n' +
  '      <span data-testid="ver">COUNTER_V1</span>\n' +
  '      <span data-testid="count">{n}</span>\n' +
  '      <button data-testid="inc" onClick={() => setN((x) => x + 1)}>inc</button>\n' +
  '    </div>\n' +
  '  );\n' +
  '}\n';

const TITLE_V1 = 'export const Title = () => <span data-testid="title">TITLE_V1</span>;\n';

const FILES: Record<string, string> = {
  'index.html':
    '<!doctype html><html><head><meta charset="utf-8"/><title>RFR</title></head>' +
    '<body><div id="root">loading</div>' +
    '<script type="module" src="/src/main.tsx"></script></body></html>',
  'src/main.tsx':
    "import { createRoot } from 'react-dom/client';\n" +
    "import { App } from './App';\n" +
    "createRoot(document.getElementById('root')).render(<App />);\n",
  'src/App.tsx': APP_V1,
  'src/Title.tsx': TITLE_V1,
  'src/Label.tsx':
    "import { label } from './label';\n" +
    'export const Label = () => <span data-testid="label">{label}</span>;\n',
  'src/label.ts': "import { word } from './word';\nexport const label = `<${word}>`;\n",
  'src/word.ts': "export const word = 'one';\n",
};

test.describe.serial('React Fast Refresh (web native zntc dev)', () => {
  let dir: string;
  let server: ChildProcess | null = null;

  test.beforeAll(async () => {
    // tests/e2e 하위에 fixture 생성 → node_modules resolution 이 tests/e2e/node_modules 도달.
    dir = await mkdtemp(join(__dirname, '..', 'rfr-fixture-'));
    for (const [name, content] of Object.entries(FILES)) {
      const fp = join(dir, name);
      await mkdir(join(fp, '..'), { recursive: true });
      await writeFile(fp, content);
    }
    server = spawn(
      'bun',
      [ZNTC_JS_CLI, 'dev', dir, '--port', String(PORT), '--jsx=automatic-dev'],
      {
        stdio: ['ignore', 'pipe', 'pipe'],
      },
    );
    await waitForServer(PORT);
  });

  test.afterAll(async () => {
    server?.kill();
    if (dir) await rm(dir, { recursive: true, force: true });
  });

  test('preamble 이 앱보다 먼저 주입되고 react-refresh 런타임을 글로벌에 노출', async ({
    page,
  }) => {
    await page.goto(`http://localhost:${PORT}/`);
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V1', { timeout: 15000 });
    // preamble 이 injectIntoGlobalHook + __ReactRefresh 를 깔았다.
    const installed = await page.evaluate(
      () =>
        (window as { __zntc_react_refresh_preamble__?: boolean })
          .__zntc_react_refresh_preamble__ === true &&
        typeof (window as { __ReactRefresh?: unknown }).__ReactRefresh === 'object',
    );
    expect(installed).toBe(true);
  });

  test('컴포넌트 편집 → 리로드 없이 반영 + 카운터 state 보존', async ({ page }) => {
    await page.goto(`http://localhost:${PORT}/`);
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V1', { timeout: 15000 });

    // state 를 올린다(카운터 → 2).
    await page.getByTestId('inc').click();
    await page.getByTestId('inc').click();
    await expect(page.getByTestId('count')).toHaveText('2');

    // 리로드 시 사라지는 window marker.
    await page.evaluate(() => ((window as { __rfMarker?: string }).__rfMarker = 'KEEP_ME'));

    // 컴포넌트 본문만 편집(hook signature 동일 → Fast Refresh 가 state 보존).
    writeFileSync(join(dir, 'src/App.tsx'), APP_V1.replace('COUNTER_V1', 'COUNTER_V2'));

    // (a) 변경 반영.
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V2', { timeout: 15000 });
    // (b) 리로드 없음(marker 생존) + (c) state 보존(카운터 여전히 2).
    expect(await page.evaluate(() => (window as { __rfMarker?: string }).__rfMarker)).toBe(
      'KEEP_ME',
    );
    await expect(page.getByTestId('count')).toHaveText('2');
    await expect(page.getByTestId('title')).toHaveText('TITLE_V1');

    // 다시 실행된 App 이 쓰는 컴포넌트를 고친다. 이름이 하나 늘어도 다음 저장이 깨지지 않는다.
    const title = TITLE_V1.replace('TITLE_V1', 'TITLE_V2');
    writeFileSync(join(dir, 'src/Title.tsx'), 'export const Other = () => null;\n' + title);
    await expect(page.getByTestId('title')).toHaveText('TITLE_V2', { timeout: 15000 });
    writeFileSync(join(dir, 'src/App.tsx'), APP_V1.replace('COUNTER_V1', 'COUNTER_V3'));
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V3', { timeout: 15000 });
    await expect(page.getByTestId('title')).toHaveText('TITLE_V2');

    // 새 파일을 만들어 import 해도, 그 import 를 다시 지워도 상태가 남는다.
    writeFileSync(
      join(dir, 'src/Badge.tsx'),
      'export const Badge = () => <span data-testid="badge">BADGE</span>;\n',
    );
    const withBadge = APP_V1.replace('<Title />', '<Title /><Badge />');
    writeFileSync(join(dir, 'src/App.tsx'), `import { Badge } from './Badge';\n${withBadge}`);
    await expect(page.getByTestId('badge')).toHaveText('BADGE', { timeout: 15000 });
    await expect(page.getByTestId('count')).toHaveText('2');
    writeFileSync(join(dir, 'src/App.tsx'), APP_V1.replace('COUNTER_V1', 'COUNTER_V5'));
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V5', { timeout: 15000 });
    await expect(page.getByTestId('badge')).not.toBeAttached();
    await expect(page.getByTestId('count')).toHaveText('2');

    // 오타를 저장했다가 고쳐도 상태가 남는다.
    writeFileSync(join(dir, 'src/App.tsx'), `${APP_V1}\nconst broken = ;\n`);
    await expect(page.locator('#zntc-error-overlay')).toBeAttached({ timeout: 15000 });
    writeFileSync(join(dir, 'src/App.tsx'), APP_V1.replace('COUNTER_V1', 'COUNTER_V4'));
    await expect(page.getByTestId('ver')).toHaveText('COUNTER_V4', { timeout: 15000 });
    await expect(page.locator('#zntc-error-overlay')).not.toBeAttached();
    expect(await page.evaluate(() => (window as { __rfMarker?: string }).__rfMarker)).toBe(
      'KEEP_ME',
    );
    await expect(page.getByTestId('count')).toHaveText('2');
  });

  test('a helper of a component updates it without losing its state', async ({ page }) => {
    await page.goto(`http://localhost:${PORT}/`);
    await expect(page.getByTestId('label')).toHaveText('<one>', { timeout: 15000 });
    await page.getByTestId('inc').click();
    await page.evaluate(() => ((window as { __rfMarker?: string }).__rfMarker = 'KEEP_ME'));
    // Neither file accepts updates. The change goes up to the component.
    for (const word of ['two', 'three']) {
      writeFileSync(join(dir, 'src/word.ts'), `export const word = '${word}';\n`);
      await expect(page.getByTestId('label')).toHaveText(`<${word}>`, { timeout: 15000 });
      await expect(page.getByTestId('count')).toHaveText('1');
      expect(await page.evaluate(() => (window as { __rfMarker?: string }).__rfMarker)).toBe(
        'KEEP_ME',
      );
    }
    // Nothing above the entry takes a change of it.
    writeFileSync(join(dir, 'src/main.tsx'), `${FILES['src/main.tsx']}console.log('saved');\n`);
    await expect(page.getByTestId('count')).toHaveText('0', { timeout: 15000 });
  });
});
