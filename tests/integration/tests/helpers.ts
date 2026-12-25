import { spawn } from 'bun';
import {
  mkdtemp,
  rm,
  writeFile,
  mkdir,
  symlink,
  realpath,
  readFile,
  readdir,
} from 'node:fs/promises';
import { readFileSync, statSync, openSync, closeSync, mkdirSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, extname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

const PROJECT_ROOT = resolve(import.meta.dir, '../../..');
export const ZNTC_BIN = join(PROJECT_ROOT, 'zig-out/bin/zntc');
/// JS CLI (NAPI 기반). `compiler.emotion` / `compiler.styledComponents` 같은 JS-only
/// 옵션을 검증하려면 Zig CLI 대신 이 경로를 사용해야 함.
export const ZNTC_JS_CLI = join(PROJECT_ROOT, 'packages/core/bin/zntc.mjs');
const INTEGRATION_NODE_MODULES = resolve(import.meta.dir, '../node_modules');
const LOOKUP_ROOTS = [join(PROJECT_ROOT, 'node_modules'), INTEGRATION_NODE_MODULES];

/// linkNodeModules 가 helper 레벨에서 해석 못 한 패키지 — 프로세스당 1회만 경고.
const warnedUnresolved = new Set<string>();

function hasPackageJson(dir: string): boolean {
  try {
    statSync(join(dir, 'package.json'));
    return true;
  } catch {
    return false;
  }
}

/// PROJECT_ROOT/node_modules 우선, tests/integration/node_modules fallback으로 패키지 존재 검사.
export function hasPackage(name: string): boolean {
  return LOOKUP_ROOTS.some((root) => hasPackageJson(join(root, name)));
}

export async function createFixture(
  files: Record<string, string>,
): Promise<{ dir: string; cleanup: () => Promise<void> }> {
  const dir = await mkdtemp(join(tmpdir(), 'zntc-integration-'));

  await Promise.all(
    Object.entries(files).map(async ([name, content]) => {
      const filePath = join(dir, name);
      await mkdir(dirname(filePath), { recursive: true });
      await writeFile(filePath, content);
    }),
  );

  return {
    dir,
    cleanup: () => rm(dir, { recursive: true, force: true }),
  };
}

const RN_ASSET_REGISTRY_STUB =
  'module.exports = { registerAsset: function(a) { return a; }, getAssetByID: function() { return null; } };\n';

/// RN 프리셋 사용 fixture 생성 — `react-native/Libraries/Image/AssetRegistry`가 자동 주입되므로
/// fixture 안에 stub 모듈을 미리 만들어 둬야 unresolved_import 진단(에러)이 발생하지 않는다.
export async function createRNFixture(
  files: Record<string, string>,
): Promise<{ dir: string; cleanup: () => Promise<void> }> {
  return createFixture({
    'node_modules/react-native/Libraries/Image/AssetRegistry.js': RN_ASSET_REGISTRY_STUB,
    'node_modules/react-native/package.json': '{"name": "react-native", "main": "index.js"}',
    ...files,
  });
}

// fixture 파일에 영구 commit된 stub을 single source로 사용 (TanStack 테스트와 공유).
const REACT_STUB = readFileSync(
  resolve(import.meta.dir, 'fixtures/rsc-directives/node_modules/react/index.js'),
  'utf-8',
);

/// react import만 resolve되면 충분한 케이스(RSC, sourcemap 등)용 react stub fixture.
/// 더 많은 패키지가 필요하면 linkNodeModules 활용.
export async function createReactStubFixture(
  files: Record<string, string>,
): Promise<{ dir: string; cleanup: () => Promise<void> }> {
  return createFixture({
    'node_modules/react/package.json': '{"name": "react", "main": "index.js"}',
    'node_modules/react/index.js': REACT_STUB,
    ...files,
  });
}

/// pnpm/bun `.pnpm/` farm symlink 레이아웃 fixture.
/// `@scope/x` 의 farm dir 은 `/` → `+` 로 escape (실 pnpm/bun 패턴).
export async function createPnpmFarmFixture(opts: {
  files: Record<string, string>;
  packages: Record<string, Record<string, string>>;
  hoist?: string[];
  deps?: Record<string, string[]>;
}): Promise<{ dir: string; cleanup: () => Promise<void> }> {
  const parsed = Object.entries(opts.packages).map(([key, files]) => {
    const at = key.lastIndexOf('@');
    if (at <= 0) {
      throw new Error(`bad package key '${key}' — expected name@version`);
    }
    const name = key.slice(0, at);
    const version = key.slice(at + 1);
    return { key, name, version, farmDirName: `${name.replace('/', '+')}@${version}`, files };
  });
  const byKey = new Map(parsed.map((p) => [p.key, p]));

  const allFiles: Record<string, string> = { ...opts.files };
  for (const { name, farmDirName, files } of parsed) {
    const prefix = `.pnpm/${farmDirName}/node_modules/${name}`;
    for (const [rel, content] of Object.entries(files)) {
      allFiles[`${prefix}/${rel}`] = content;
    }
  }

  const fixture = await createFixture(allFiles);

  const links: Array<{ linkRel: string; targetRel: string }> = [];

  const hoistSet = new Set(opts.hoist ?? parsed.map(({ key }) => key));
  for (const { key, name, farmDirName } of parsed) {
    if (!hoistSet.has(key)) continue;
    links.push({
      linkRel: `node_modules/${name}`,
      targetRel: `.pnpm/${farmDirName}/node_modules/${name}`,
    });
  }

  for (const [dependerKey, depKeys] of Object.entries(opts.deps ?? {})) {
    const depender = byKey.get(dependerKey);
    if (!depender) {
      throw new Error(`unknown depender '${dependerKey}' in opts.deps`);
    }
    for (const depKey of depKeys) {
      const dep = byKey.get(depKey);
      if (!dep) {
        throw new Error(`unknown dep '${depKey}' for '${dependerKey}'`);
      }
      links.push({
        linkRel: `.pnpm/${depender.farmDirName}/node_modules/${dep.name}`,
        targetRel: `.pnpm/${dep.farmDirName}/node_modules/${dep.name}`,
      });
    }
  }

  const parentDirs = new Set(links.map(({ linkRel }) => dirname(linkRel)));
  await Promise.all([...parentDirs].map((d) => mkdir(join(fixture.dir, d), { recursive: true })));

  await Promise.all(
    links.map(({ linkRel, targetRel }) =>
      symlink(relative(dirname(linkRel), targetRel), join(fixture.dir, linkRel)),
    ),
  );

  return fixture;
}

/// LOOKUP_ROOTS에서 패키지를 찾아 fixture dir로 symlink. 패키지 단위 병렬 실행.
/// plugin host의 dynamic import + ZNTC 번들 resolve 양쪽에서 사용.
///
/// symlink 자체는 존재하지 않는 target으로도 생성되므로, 먼저 target 존재를
/// 확인한 뒤에 심볼릭 링크를 만든다 (broken symlink 방지).
///
/// `extraRoots` 옵션: 기본 LOOKUP_ROOTS 보다 우선해서 검색할 추가 root.
/// 격리 fixture (예: emotion v10) 의 node_modules 를 v11 보다 먼저 매칭하기 위함.
export async function linkNodeModules(
  dir: string,
  packages: string[],
  options: { extraRoots?: string[] } = {},
): Promise<void> {
  const roots = [...(options.extraRoots ?? []), ...LOOKUP_ROOTS];
  const nmDir = join(dir, 'node_modules');
  await mkdir(nmDir, { recursive: true });
  const scopes = new Set(packages.filter((p) => p.startsWith('@')).map((p) => p.split('/')[0]));
  await Promise.all([...scopes].map((s) => mkdir(join(nmDir, s), { recursive: true })));

  // 순차 처리 필수 — 이미 해석된 패키지 실경로를 그 transitive dep 의 해석 기점으로
  // 재사용하므로(resolvePackageDir 3단계). 해석 실패 시 throw 하지 않고 스킵하는 것은
  // 의도된 tolerant 계약(번들러 store 해석에 위임; styled-components 의 tslib 등).
  const resolvedDirs: string[] = [];
  for (const pkg of packages) {
    const target = await resolvePackageDir(pkg, roots, resolvedDirs);
    if (!target) {
      if (!warnedUnresolved.has(pkg)) {
        warnedUnresolved.add(pkg);
        console.warn(
          `[linkNodeModules] '${pkg}' 미해석 — 심링크 스킵 (번들러 store 해석에 위임). ` +
            `CI/OS 별 resolve 차이로 깨질 수 있으니 루트 워크스페이스 설치 여부 확인.`,
        );
      }
      continue;
    }
    resolvedDirs.push(target);
    try {
      await symlink(target, join(nmDir, pkg));
    } catch (e) {
      // 동일 scope 내 중복 등으로 이미 존재하면 무시 (멱등).
      if ((e as NodeJS.ErrnoException)?.code !== 'EEXIST') throw e;
    }
  }
}

/// 패키지의 실제 디렉터리를 해석한다.
/// 1) LOOKUP_ROOTS 의 top-level `<root>/<pkg>/package.json`
/// 2) 각 root 기준 Node 모듈 해석 (`<pkg>/package.json` exports → 없으면 entry 에서 상위 탐색)
/// 3) 이미 해석된 패키지 디렉터리 기준 Node 해석 (transitive dep — store-nested sibling 포함)
async function resolvePackageDir(
  pkg: string,
  roots: string[],
  resolvedDirs: string[],
): Promise<string | null> {
  for (const root of roots) {
    const target = join(root, pkg);
    if (!hasPackageJson(target)) continue;
    // 심링크(PROJECT_ROOT/node_modules/@tanstack/react-query → bun store)를 realpath
    // 정규화. 미정규화 시 이 dir 기점 transitive 해석(query-core)이 심링크 traversal
    // 동작에 의존해 OS/실행순서마다 달라진다 — CI(ubuntu) 비결정 깨짐의 근인.
    return await realpath(target);
  }
  const bases = [
    ...roots.map((r) => join(r, 'index.js')),
    ...resolvedDirs.map((d) => join(d, 'package.json')),
  ];
  for (const base of bases) {
    const dir = resolveViaNode(pkg, base);
    if (dir) return dir;
  }
  return null;
}

function resolveViaNode(pkg: string, fromFile: string): string | null {
  const req = createRequire(fromFile);
  try {
    return dirname(req.resolve(`${pkg}/package.json`));
  } catch {}
  // exports 가 `./package.json` 을 막는 패키지: entry 를 해석한 뒤 package.json 까지
  // 상위 탐색 (파일시스템 루트 도달 시 종료).
  try {
    let cur = dirname(req.resolve(pkg));
    for (;;) {
      if (hasPackageJson(cur)) return cur;
      const parent = dirname(cur);
      if (parent === cur) break;
      cur = parent;
    }
  } catch {}
  return null;
}

/// emotion v10 격리 fixture (`tests/integration/fixtures/emotion-v10/node_modules`).
/// `linkNodeModules({ extraRoots: [EMOTION_V10_FIXTURE_NODE_MODULES] })` 형태로 사용.
export const EMOTION_V10_FIXTURE_NODE_MODULES = resolve(
  import.meta.dir,
  '../fixtures/emotion-v10/node_modules',
);

/// emotion v10 fixture 가 설치돼 있는지 검사 — `bun install` 이 실행됐는지.
/// CI 에서 fixture install 을 빼먹은 경우 `describe.skipIf` 로 우회 가능.
export function hasEmotionV10Fixture(): boolean {
  try {
    statSync(join(EMOTION_V10_FIXTURE_NODE_MODULES, '@emotion/core/package.json'));
    return true;
  } catch {
    return false;
  }
}

interface RunOptions {
  env?: Record<string, string | undefined>;
}

async function runCmd(
  cmd: string[],
  options?: RunOptions,
): Promise<{ stdout: string; stderr: string; exitCode: number }> {
  const proc = spawn({
    cmd,
    stdout: 'pipe',
    stderr: 'pipe',
    ...(options?.env && { env: options.env }),
  });

  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);

  return { stdout, stderr, exitCode };
}

export async function runZntc(
  args: string[],
  options?: RunOptions,
): Promise<{ stdout: string; stderr: string; exitCode: number }> {
  return runCmd([ZNTC_BIN, ...args], options);
}

export async function sha256OfFile(filePath: string): Promise<{ hash: string; size: number }> {
  const buf = await readFile(filePath);
  return { hash: createHash('sha256').update(buf).digest('hex'), size: buf.byteLength };
}

/// 디렉토리 내 모든 파일을 path 사전순으로 정렬해 SHA256+size 수집. 결정성 게이트 / outdir
/// 모드 결과 비교용. recursive 탐색, withFileTypes 로 stat 호출 제거, Promise.all 병렬 hash.
export async function dirContentsHash(
  dir: string,
): Promise<Array<{ path: string; hash: string; size: number }>> {
  const dirents = await readdir(dir, { recursive: true, withFileTypes: true });
  const files = dirents
    .filter((d) => d.isFile())
    .map((d) => relative(dir, join(d.parentPath, d.name)))
    .sort();
  const hashes = await Promise.all(files.map((f) => sha256OfFile(join(dir, f))));
  return files.map((path, i) => ({ path, ...hashes[i] }));
}

/// fixture 생성 → ZNTC 실행 → 자동 cleanup 한 번에 묶는 헬퍼. caller 의 try/finally
/// 보일러플레이트 제거. `entry` 는 `files` 의 key 중 하나여야 하며, 절대경로로
/// 변환되어 args 의 마지막에 추가된다. 호출자는 result 의 stdout/stderr/exitCode 만
/// 검증하면 됨 — cleanup 은 throw 경로에서도 보장.
export async function runFixture(
  files: Record<string, string>,
  entry: string = 'input.ts',
  args: string[] = [],
  options?: RunOptions,
): Promise<{ stdout: string; stderr: string; exitCode: number }> {
  const fixture = await createFixture(files);
  try {
    return await runZntc([...args, join(fixture.dir, entry)], options);
  } finally {
    await fixture.cleanup();
  }
}

/// Transpile-only (no `--bundle`) helper. ZNTC 의 *transpile* path 단독 동작을
/// 격리 검증할 때 사용. `bundleAndRun` 은 `--bundle` 을 강제하므로 inner-name
/// elision 같은 별도 pass 와 섞여 transpile 단독 동작을 잡아내기 어렵다 (#2194,
/// #2197). source 를 임시 파일에 쓰고 ZNTC 로 트랜스파일 → bun 으로 실행 → stdout/stderr
/// 비교를 한 번에.
export async function transpileAndRun(
  source: string,
  extraArgs: string[] = [],
  opts: { ext?: 'ts' | 'tsx' | 'js' | 'jsx' } = {},
): Promise<{
  transpileExitCode: number;
  transpileStderr: string;
  runOutput: string;
  runStderr: string;
  cleanup: () => Promise<void>;
}> {
  const dir = await mkdtemp(join(tmpdir(), 'zntc-transpile-'));
  const inFile = join(dir, `in.${opts.ext ?? 'ts'}`);
  const outFile = join(dir, 'out.js');
  await writeFile(inFile, source);
  const r = await runZntc([inFile, '-o', outFile, ...extraArgs]);
  const exec = await runCmd(['bun', 'run', outFile]);
  return {
    transpileExitCode: r.exitCode,
    transpileStderr: r.stderr,
    runOutput: exec.stdout.trimEnd(),
    runStderr: exec.stderr.trimEnd(),
    cleanup: async () => rm(dir, { recursive: true, force: true }),
  };
}

/// Node로 JS 파일을 실행. exit != 0 시 stdout/stderr를 포함한 에러 throw (디버깅 편의).
export async function runNode(file: string): Promise<{ stdout: string; stderr: string }> {
  const { stdout, stderr, exitCode } = await runCmd(['node', file]);
  if (exitCode !== 0) {
    throw new Error(
      `node '${file}' exited ${exitCode}\n--- stdout ---\n${stdout}\n--- stderr ---\n${stderr}`,
    );
  }
  return { stdout: stdout.trim(), stderr };
}

// ─── watch-json 테스트 공용 헬퍼 ───

/// `zntc --watch-json ...`을 직접 spawn하고 stdout을 jsonOutPath로 리다이렉트.
/// bun test가 child process stdout pipe를 제대로 처리 못 해서 파일 리다이렉트 방식 사용.
/// `sh -c` 래퍼는 사용하지 않는다 — `proc.kill()` 이 sh 만 죽이고 자식 zntc 는
/// 좀비로 남는 leak (#2945 후속) 회피. fd 를 open 해서 stdio 로 직접 넘긴다.
export function spawnWatchJson(
  args: string[],
  jsonOutPath: string,
  cwd?: string,
): import('node:child_process').ChildProcess {
  const { spawn: spawnChild } = require('node:child_process');
  const fd = openSync(jsonOutPath, 'w');
  try {
    return spawnChild(ZNTC_BIN, args, { cwd, stdio: ['ignore', fd, 'ignore'] });
  } finally {
    // child 가 fd duplicate 를 들고 있으므로 부모는 즉시 닫아도 안전.
    closeSync(fd);
  }
}

/**
 * 프로세스 메모리(KB) 샘플링.
 *
 * macOS: `footprint` 의 phys_footprint (Activity Monitor 의 "메모리" 값). RSS 는 시스템
 * 메모리 압박 시 압축·회수된 페이지가 빠졌다가 다시 접근하면 돌아와 궤적이 출렁인다 —
 * 다른 무거운 프로세스와 함께 돌면 14→18→10→17MB 처럼 오르내려 누수 없이도 steady slope 가
 * 임계를 넘었다. phys_footprint 는 압축 메모리까지 포함해 그 영향을 받지 않는다.
 * 그 외: `ps -o rss=`.
 */
export async function sampleMemoryKB(pid: number): Promise<number> {
  const darwin = process.platform === 'darwin';
  const proc = Bun.spawn({
    cmd: darwin ? ['footprint', String(pid)] : ['ps', '-o', 'rss=', '-p', String(pid)],
    stdout: 'pipe',
    stderr: 'pipe',
  });
  const stdout = await new Response(proc.stdout).text();
  await proc.exited;
  if (darwin) {
    const m = /Footprint:\s*([\d.]+)\s*(B|KB|MB|GB)/.exec(stdout);
    if (!m)
      throw new Error(
        `failed to parse footprint for pid ${pid}: ${JSON.stringify(stdout.slice(0, 200))}`,
      );
    const scale = { B: 1 / 1024, KB: 1, MB: 1024, GB: 1024 * 1024 }[
      m[2] as 'B' | 'KB' | 'MB' | 'GB'
    ];
    return Math.round(Number.parseFloat(m[1]) * scale);
  }
  const rss = Number.parseInt(stdout.trim(), 10);
  if (Number.isNaN(rss)) {
    throw new Error(`failed to parse RSS for pid ${pid}: ${JSON.stringify(stdout)}`);
  }
  return rss;
}

/// watch 프로세스를 kill하고 종료를 기다림. 2초 후 SIGKILL fallback — 좀비 방지.
/// Bun 의 child_process 호환층에서 `proc.kill()` 이 자식 PID 에 시그널을 정확히
/// 전달하지 않는 경우가 관찰되어, `process.kill(proc.pid, signal)` 로 명시적
/// 송신한다 (orphan 좀비 방지).
export function killAndWait(proc: import('node:child_process').ChildProcess): Promise<void> {
  return new Promise<void>((resolve) => {
    if (proc.exitCode !== null) {
      resolve();
      return;
    }
    const pid = proc.pid;
    const sendSignal = (signal: NodeJS.Signals) => {
      if (pid === undefined) return;
      try {
        process.kill(pid, signal);
      } catch {}
    };
    const timeout = setTimeout(() => {
      sendSignal('SIGKILL');
      resolve();
    }, 2000);
    proc.on('exit', () => {
      clearTimeout(timeout);
      resolve();
    });
    sendSignal('SIGTERM');
  });
}

/** 증분 파싱 상태 — waitForNdjsonLines의 offset/parsedCount를 호출부에서 유지하기 위함. */
export interface NdjsonTail<T = Record<string, unknown>> {
  parsed: T[];
  offset: number;
}

/** NdjsonTail 초기 상태. */
export function createNdjsonTail<T = Record<string, unknown>>(): NdjsonTail<T> {
  return { parsed: [], offset: 0 };
}

/// ndjson 파일을 폴링하며 `tail`에 새 라인을 누적 파싱. `minLines` 충족 시 반환.
/// 루프에서 호출하면 매번 전체 파일이 아닌 offset 이후만 재파싱 (O(N²) 방지).
export async function waitForNdjsonLines<T = Record<string, unknown>>(
  path: string,
  minLines: number,
  tail: NdjsonTail<T>,
  opts: { timeoutMs?: number; pollMs?: number } = {},
): Promise<T[]> {
  const timeoutMs = opts.timeoutMs ?? 10000;
  const pollMs = opts.pollMs ?? 100;
  const deadline = Date.now() + timeoutMs;

  while (Date.now() < deadline) {
    try {
      const buf = readFileSync(path, 'utf8');
      if (buf.length > tail.offset) {
        // \n 기준 라인 분리. 부분 라인은 다음 폴링에서 처리.
        const newContent = buf.slice(tail.offset);
        const lastNl = newContent.lastIndexOf('\n');
        if (lastNl >= 0) {
          const complete = newContent.slice(0, lastNl);
          tail.offset += lastNl + 1;
          for (const line of complete.split('\n')) {
            if (!line) continue;
            try {
              tail.parsed.push(JSON.parse(line) as T);
            } catch {
              // 부분 라인이나 쓰기 중간 상태 — 스킵 (offset은 이미 이동)
            }
          }
        }
      }
      if (tail.parsed.length >= minLines) return tail.parsed;
    } catch {
      /* 파일 아직 없음 */
    }
    await new Promise((r) => setTimeout(r, pollMs));
  }
  throw new Error(
    `timeout waiting for ${minLines} ndjson lines in ${path} (got ${tail.parsed.length})`,
  );
}

/// `bin` 옵션:
///   - `"zig"` (기본) — Zig CLI (`zntc` 바이너리). 빠르고 standalone.
///   - `"js"` — JS CLI (`packages/core/bin/zntc.mjs` via bun). NAPI 기반.
///     `compiler.emotion` / `compiler.styledComponents` 같은 JS-only 옵션이
///     `zntc.config.json` 으로부터 NAPI 로 forward 되는지 검증할 때 사용.
export async function runZntcInDir(
  dir: string,
  args: string[],
  options: { bin?: 'zig' | 'js' } = {},
): Promise<{ stdout: string; stderr: string; exitCode: number }> {
  const cmd = options.bin === 'js' ? ['bun', ZNTC_JS_CLI, ...args] : [ZNTC_BIN, ...args];
  const proc = spawn({ cmd, stdout: 'pipe', stderr: 'pipe', cwd: dir });
  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  return { stdout, stderr, exitCode };
}

/// `zntc.config.json` / CLI flag 통합 테스트의 `mkdtempSync → write → runZntcInDir`
/// 보일러플레이트 흡수. caller 는 `cleanup` 만 afterEach 에 등록하면 됨.
///
/// `--bundle <entry>` 와 `-o outFile` (또는 `--outdir outDir`) 은 자동 주입 — caller 는
/// 추가 옵션만 `args` 에 전달. `outDir` 명시 시 outFile 대신 outdir 모드.
export async function runConfigBundle(opts: {
  files: Record<string, string>;
  /** entry 상대 경로 (fixture dir 기준). 기본 `index.ts`. */
  entry?: string;
  /** 추가 CLI 옵션 (`--bundle` / `-o` / `--outdir` 은 자동 주입). */
  args?: string[];
  /** outdir 모드 명시 (없으면 `-o out.js` 모드). */
  outDir?: string;
}): Promise<{
  dir: string;
  /** `-o` 모드에서 set. outDir 모드면 undefined. */
  outFile?: string;
  /** `--outdir` 모드에서 set. 기본 모드면 undefined. */
  outDir?: string;
  stdout: string;
  stderr: string;
  exitCode: number;
  cleanup: () => Promise<void>;
}> {
  const { dir, cleanup } = await createFixture(opts.files);
  const entry = opts.entry ?? 'index.ts';
  const useOutDir = opts.outDir !== undefined;
  const outFile = useOutDir ? undefined : join(dir, 'out.js');
  const outDir = useOutDir ? join(dir, opts.outDir!) : undefined;
  const ioArgs = useOutDir ? ['--outdir', outDir!] : ['-o', outFile!];
  const result = await runZntcInDir(dir, [
    '--bundle',
    join(dir, entry),
    ...ioArgs,
    ...(opts.args ?? []),
  ]);
  return { dir, outFile, outDir, ...result, cleanup };
}

export async function bundleAndRun(
  files: Record<string, string>,
  entry: string = 'index.ts',
  extraArgs: string[] = [],
  options: { env?: Record<string, string | undefined> } = {},
): Promise<{
  bundleOutput: string;
  bundleStderr: string;
  runOutput: string;
  runStderr: string;
  exitCode: number;
  cleanup: () => Promise<void>;
}> {
  const { dir, cleanup } = await createFixture(files);
  const outFile = join(dir, 'out.js');

  try {
    const bundle = await runZntc(
      ['--bundle', join(dir, entry), '-o', outFile, ...extraArgs],
      options.env ? { env: options.env } : undefined,
    );

    if (bundle.exitCode !== 0) {
      throw new Error(`ZNTC bundle failed: ${bundle.stderr}`);
    }

    const run = await runCmd(['bun', 'run', outFile]);

    return {
      bundleOutput: readFileSync(outFile, 'utf-8'),
      bundleStderr: bundle.stderr,
      runOutput: run.stdout.trim(),
      runStderr: run.stderr,
      exitCode: run.exitCode,
      cleanup,
    };
  } catch (e) {
    await cleanup();
    throw e;
  }
}

// ─── outputFiles 검사/기록 공용 헬퍼 ───

/** outputFiles 에서 특정 문자열을 포함하는 첫 산출물. */
export const byContent = <T extends { text: string }>(outs: T[], needle: string): T | undefined =>
  outs.find((o) => o.text.includes(needle));

/** outputFiles 를 dir 에 경로 보존(중첩 디렉터리 생성)하여 기록. 멀티-청크
 *  번들을 `runNode` 로 실제 실행 검증할 때 사용. */
export function writeOutputs(dir: string, outs: { path: string; text: string }[]): void {
  for (const o of outs) {
    const abs = join(dir, o.path);
    mkdirSync(dirname(abs), { recursive: true });
    writeFileSync(abs, o.text);
  }
}

/** IIFE-split 산출물을 시뮬레이션 환경에서 실행하는 `.cjs` 드라이버 기록.
 *  비-entry 청크를 먼저 eval(자기설치형 register, load-order=entry 마지막),
 *  그 다음 entry. `env` 별 동적 로더 분기 스텁:
 *  - `'dom'`: `document` 스텁 — `<script>` 주입을 동기 eval+onload 로.
 *  - `'worker'`: `globalThis.importScripts` 스텁(document 없음 → importScripts 분기).
 *  - `'nondom'`: 스텁 없음 — 로더가 동적 `import(url)` 폴백 사용(호출부가
 *    `publicPath: file://<dir>/` 로 빌드해야 url 해석 가능).
 *  `nonce`(dom 전용): 지정 시 `globalThis.__zntc_nonce` 설정 → 로더가 주입
 *  `<script>` 에 nonce 부여. dom `createElement` 스텁은 `setAttribute("nonce")`
 *  를 `NONCE:<v>` 로 stdout 기록(미지정 시 미호출 → 무출력). 반환: 드라이버
 *  절대경로(`runNode` 로 실행). */
export function writeIifeDriver(
  dir: string,
  entryFile: string,
  allJs: string[],
  env: 'dom' | 'worker' | 'nondom',
  nonce?: string | null,
): string {
  const others = allJs.filter((p) => p !== entryFile);
  // dom createElement 스텁은 setAttribute 기록기 포함 — __zntc_nonce 설정 시
  // 로더가 s.setAttribute("nonce",..) 호출(없으면 미호출). 빈 객체 `{}` 면
  // nonce 설정 시 setAttribute 부재로 crash → 항상 recorder 객체 반환.
  const noncePrefix = nonce ? `globalThis.__zntc_nonce=${JSON.stringify(nonce)};` : '';
  const stub =
    env === 'dom'
      ? `${noncePrefix}globalThis.__zntc_public_path="";globalThis.document={createElement(){return {setAttribute(k,v){if(k==="nonce")console.log("NONCE:"+v);}};},head:{appendChild(s){try{ev(s.src);if(s.onload)s.onload();}catch(e){if(s.onerror)s.onerror(e);}}}};`
      : env === 'worker'
        ? 'globalThis.importScripts=function(u){ev(u);};'
        : ''; // nondom: 스텁 없음, import(url) 폴백
  const driver = join(dir, `__iife_${env}${nonce ? '_nonce' : ''}.cjs`);
  writeFileSync(
    driver,
    `const fs=require("fs"),path=require("path");const here=${JSON.stringify(dir)};
function ev(f){(0,eval)(fs.readFileSync(path.isAbsolute(f)?f:path.join(here,f),"utf8"));}
${stub}
${others.map((f) => `ev(${JSON.stringify(f)});`).join('\n')}
ev(${JSON.stringify(entryFile)});
`,
  );
  return driver;
}

/** `dir` 의 JS 파일이 읽지만 아무도 선언하지 않는 이름. 실행이 닿지 않는 곳도 찾는다. */
export async function undeclaredNames(dir: string): Promise<string[]> {
  const { default: ts } = await import('typescript');
  const files = (await readdir(dir, { recursive: true }))
    .filter((name) => /\.[cm]?js$/.test(name) && !name.includes('node_modules'))
    .map((name) => join(dir, name));
  const program = ts.createProgram(files, {
    allowJs: true,
    checkJs: true,
    noEmit: true,
    types: [],
    lib: ['lib.esnext.d.ts', 'lib.dom.d.ts'],
    target: ts.ScriptTarget.ESNext,
    module: ts.ModuleKind.ESNext,
    moduleDetection: ts.ModuleDetectionKind.Force,
  });
  const names = new Set<string>();
  for (const file of program.getSourceFiles()) {
    if (file.isDeclarationFile) continue;
    for (const { code, start, length } of program.getSemanticDiagnostics(file)) {
      // "Cannot find name", with and without a suggestion, and the same for `{ name }`.
      if (![2304, 2552, 18004].includes(code)) continue;
      const name = file.text.slice(start, start! + length!);
      if (!name.startsWith('__zntc_') && name !== 'define') names.add(name);
    }
  }
  return [...names].sort();
}

// ─── 출력 배치 × 형식 실행 헬퍼 ───

/** 나뉜 IIFE 출력 `out` 을 앱처럼 불러오는 모듈을 쓰고 그 URL 을 돌려준다: 다른 엔트리를 뺀 청크를 먼저 실행하고
 *  `entries[0]` 을 마지막에 실행한다. */
export function writeScriptLoader(out: string, entries: string[]): string {
  const file = join(out, '__load.mjs');
  writeFileSync(
    file,
    `import { readFileSync, readdirSync } from 'node:fs'; import vm from 'node:vm';
const dir = import.meta.dirname + '/', entries = ${JSON.stringify(entries)};
const run = (name) => vm.runInThisContext(readFileSync(dir + name, 'utf8'), { filename: dir + name });
for (const name of readdirSync(dir)) if (name.endsWith('.js') && !entries.includes(name)) run(name);
run(entries[0]);`,
  );
  return pathToFileURL(file).href;
}

export type OutputLayout = 'single' | 'splitting' | 'preserve-modules';
export type OutputFormat = 'esm' | 'cjs' | 'iife' | 'umd';

export const OUTPUT_LAYOUTS: [OutputLayout, OutputFormat][] = [
  ...(['esm', 'cjs', 'iife', 'umd'] as const).map((f): [OutputLayout, OutputFormat] => [
    'single',
    f,
  ]),
  ...(['esm', 'cjs', 'iife', 'umd'] as const).map((f): [OutputLayout, OutputFormat] => [
    'splitting',
    f,
  ]),
  ...(['esm', 'cjs'] as const).map((f): [OutputLayout, OutputFormat] => ['preserve-modules', f]),
];

/** `dir` 의 엔트리를 묶고 결과를 Node 로 실행한다. 반환값은 엔트리마다의 stdout.
 *  나뉜 IIFE/UMD 청크는 `<script>` 로 불러오는 출력이라 `writeIifeDriver` 로 실행한다.
 *  빌드나 실행이 실패하면 throw. */
export async function buildAndRunEntries(
  dir: string,
  entries: string[],
  [layout, format]: [OutputLayout, OutputFormat],
  args: string[] = [],
): Promise<string[]> {
  const out = await mkdtemp(join(dir, 'out-'));
  await writeFile(
    join(out, 'package.json'),
    JSON.stringify({ type: format === 'esm' ? 'module' : 'commonjs' }),
  );
  const outputName = (entry: string) => entry.slice(0, -extname(entry).length) + '.js';
  const built = await runZntc([
    '--bundle',
    ...entries.map((entry) => join(dir, entry)),
    `--format=${format}`,
    '--platform=node',
    ...(layout === 'single'
      ? ['-o', join(out, outputName(entries[0]))]
      : [`--${layout}`, '--outdir', out]),
    ...(layout === 'preserve-modules' ? [`--preserve-modules-root=${dir}`] : []),
    ...args,
  ]);
  if (built.exitCode !== 0) throw new Error(`build failed: ${built.stderr}`);

  const outputs: string[] = [];
  for (const entry of entries) {
    const file = outputName(entry);
    if (layout !== 'splitting' || format === 'esm' || format === 'cjs') {
      outputs.push((await runNode(join(out, file))).stdout);
      continue;
    }
    const scripts = (await readdir(out)).filter(
      (name) => name.endsWith('.js') && !entries.some((e) => e !== entry && outputName(e) === name),
    );
    outputs.push((await runNode(writeIifeDriver(out, file, scripts, 'worker'))).stdout);
  }
  return outputs;
}
