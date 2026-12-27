/**
 * @zntc/wasm — ZNTC TypeScript 트랜스파일러 WASM 바인딩
 *
 * @example
 * ```ts
 * import { init, transpile } from "@zntc/wasm";
 * await init();
 * const result = transpile("const x: number = 1;", { target: "es5" });
 * console.log(result.code);
 * ```
 */

export type { Target, Platform, TranspileOptions, TranspileResult } from '../shared/index';
import type { Target, TranspileOptions, TranspileResult } from '../shared/index';
import { buildOptionsJson, targetToUnsupported } from '../shared/index';

// ─── WASM Instance ───

interface WasmExports {
  memory: WebAssembly.Memory;
  alloc(len: number): number;
  dealloc(ptr: number, len: number): void;
  transpile(
    srcPtr: number,
    srcLen: number,
    filePtr: number,
    fileLen: number,
    optsJsonPtr: number,
    optsJsonLen: number,
  ): bigint;
  get_error_ptr(): number;
  get_error_len(): number;
}

let wasm: WasmExports | null = null;
const encoder = new TextEncoder();
const decoder = new TextDecoder();

// WebAssembly exposes i32 and i64 as signed values. A wasm32 address in the
// upper half of the 4 GiB memory must be unsigned before JS uses it as an offset.
function unpackResult(packed: bigint): { ptr: number; len: number } {
  return { ptr: Number(packed >> 32n) >>> 0, len: Number(packed & 0xffffffffn) };
}

// ─── 최소 WASI shim ───

function createWasiImports(memory: () => WebAssembly.Memory) {
  // bundler 빌드 (wasi-musl) 가 dispatch 하는 모든 wasi_snapshot_preview1 fn stub 제공.
  // transpile 빌드는 일부 fn 만 호출 — 미호출 stub 은 link 영향 0.
  // 대부분 stub 은 0 (errno_success) 반환 — bundler 가 실제 OS 의존 호출 안 한다는 가정.
  const ok = () => 0;

  return {
    wasi_snapshot_preview1: {
      fd_write(fd: number, iovs_ptr: number, iovs_len: number, nwritten_ptr: number): number {
        const mem = new DataView(memory().buffer);
        const bytes = new Uint8Array(memory().buffer);
        const iovs = iovs_ptr >>> 0;
        let written = 0;
        for (let i = 0; i < iovs_len; i++) {
          const ptr = mem.getUint32(iovs + i * 8, true);
          const len = mem.getUint32(iovs + i * 8 + 4, true);
          const chunk = bytes.slice(ptr, ptr + len);
          if (fd === 2) console.error(decoder.decode(chunk));
          written += len;
        }
        mem.setUint32(nwritten_ptr >>> 0, written, true);
        return 0;
      },
      fd_read: ok,
      fd_seek: ok,
      fd_pwrite: ok,
      fd_pread: ok,
      fd_close: ok,
      fd_fdstat_get: ok,
      fd_fdstat_set_flags: ok,
      fd_filestat_get: ok,
      // Zig 0.16 std.Io.File 가 새로 dispatch 하는 wasi fn 들 (set 계열은 결과 무시,
      // fd_readdir 는 실제 dir 순회를 zntc_fs 가 담당하므로 EBADF 로 fallback 안전).
      fd_filestat_set_times: ok,
      fd_filestat_set_size: ok,
      fd_readdir: () => 8,
      // EBADF (8) 반환 — wasi-musl libc 가 "valid fd 없음" 으로 처리 후 fallback. 0 반환
      // 시 musl 이 gibberish 메모리 read 시도 → panic. EBADF 가 안전.
      fd_prestat_get: () => 8,
      fd_prestat_dir_name: ok,
      fd_sync: ok,
      random_get(buf_ptr: number, buf_len: number): number {
        const bytes = new Uint8Array(memory().buffer, buf_ptr >>> 0, buf_len >>> 0);
        if (typeof globalThis.crypto !== 'undefined') {
          crypto.getRandomValues(bytes);
        } else {
          for (let i = 0; i < buf_len; i++) bytes[i] = (Math.random() * 256) | 0;
        }
        return 0;
      },
      // clock_id: 0=realtime(Date.now ms 해상도), 1/2/3=monotonic/cputime(performance.now).
      // precision 인자는 WASI spec 상 hint 일뿐 무시. 결과는 u64 ns LE 로 timestamp_ptr 기록.
      // 정확도는 호스트 브라우저의 reduced-precision 정책에 종속 (보통 100μs~1ms 단위).
      clock_time_get(clock_id: number, _precision: bigint, ts_ptr: number): number {
        const mem = new DataView(memory().buffer);
        const ns =
          clock_id === 0
            ? BigInt(Date.now()) * 1_000_000n
            : BigInt(Math.floor(performance.now() * 1_000_000));
        mem.setBigUint64(ts_ptr >>> 0, ns, true);
        return 0;
      },
      clock_res_get(_clock_id: number, ts_ptr: number): number {
        const mem = new DataView(memory().buffer);
        mem.setBigUint64(ts_ptr >>> 0, 1_000_000n, true); // 1 ms resolution
        return 0;
      },
      // args/environ — bundler 는 명시적 옵션 전달, args/env 미사용.
      args_sizes_get(argc_ptr: number, argv_buf_size_ptr: number): number {
        const mem = new DataView(memory().buffer);
        mem.setUint32(argc_ptr >>> 0, 0, true);
        mem.setUint32(argv_buf_size_ptr >>> 0, 0, true);
        return 0;
      },
      args_get: ok,
      environ_sizes_get(envc_ptr: number, env_buf_size_ptr: number): number {
        const mem = new DataView(memory().buffer);
        mem.setUint32(envc_ptr >>> 0, 0, true);
        mem.setUint32(env_buf_size_ptr >>> 0, 0, true);
        return 0;
      },
      environ_get: ok,
      proc_exit(code: number): void {
        throw new Error(`zntc-wasm: proc_exit(${code})`);
      },
      sched_yield: ok,
      poll_oneoff: ok,
      // path_* — bundler 는 fs.zig 의 zntc_fs callback 통과, 정상 경로에선 wasi path_*
      // 미호출. 단 wasi-musl 의 일부 함수 (e.g. realpath) 가 path_filestat_get 호출
      // 시도 가능 → EBADF 로 fallback. ok 반환 (0) 하면 gibberish 메모리 read panic.
      path_open: () => 8,
      path_filestat_get: () => 8,
      path_unlink_file: ok,
      path_create_directory: ok,
      path_remove_directory: ok,
      path_rename: ok,
      path_link: ok,
      path_symlink: ok,
      path_readlink: () => 8,
      path_filestat_set_times: ok,
    },
    // wasi-libc 의 pthread_create 가 dispatch — single-thread 환경 (Node/Bun) 에선
    // -1 (ENOSYS) 반환 → bundler 의 std.Thread.spawn 이 single-thread fallback.
    // Worker 활용은 Phase 3 (#1885).
    wasi: {
      'thread-spawn': () => -1,
    },
  };
}

// ─── 문자열 헬퍼 ───

function writeString(s: string): [number, number] {
  const bytes = encoder.encode(s);
  const ptr = wasm!.alloc(bytes.length) >>> 0;
  if (ptr === 0) throw new Error('zntc-wasm: alloc failed');
  new Uint8Array(wasm!.memory.buffer, ptr, bytes.length).set(bytes);
  return [ptr, bytes.length];
}

function readString(ptr: number, len: number): string {
  return decoder.decode(new Uint8Array(wasm!.memory.buffer, ptr >>> 0, len >>> 0));
}

// ─── Public API ───

/// 입력을 WebAssembly instantiate 가능한 source 로 정규화. undefined 면 default
/// .wasm 파일 (Node.js 환경) 을 동적으로 읽음.
async function resolveWasmSource(
  input: URL | string | Request | Response | BufferSource | WebAssembly.Module | undefined,
  defaultFile: string,
): Promise<BufferSource | WebAssembly.Module | Response> {
  if (input === undefined) {
    const fs = await import('node:fs');
    const path = await import('node:path');
    const url = await import('node:url');
    const __dirname = path.dirname(url.fileURLToPath(import.meta.url));
    // dist/index.js 기준으로 .wasm 은 publish layout 상 package root 에 있음.
    // dist/ 안에 wasm 을 둘 수도 있어 두 위치 모두 시도.
    const candidates = [path.join(__dirname, defaultFile), path.join(__dirname, '..', defaultFile)];
    for (const candidate of candidates) {
      if (fs.existsSync(candidate)) return fs.readFileSync(candidate);
    }
    throw new Error(`zntc-wasm: ${defaultFile} not found near ${__dirname}`);
  }
  if (input instanceof WebAssembly.Module) return input;
  if (input instanceof Response) return input;
  if (input instanceof ArrayBuffer || ArrayBuffer.isView(input)) {
    return input as BufferSource;
  }
  return await fetch(input as string | URL | Request);
}

/// source + imports 로 WebAssembly instance 생성. Module/Response/BufferSource 분기 처리.
async function instantiateWasm(
  source: BufferSource | WebAssembly.Module | Response,
  imports: WebAssembly.Imports,
): Promise<WebAssembly.Instance> {
  if (source instanceof WebAssembly.Module) {
    return new WebAssembly.Instance(source, imports);
  }
  if (source instanceof Response) {
    const result = await WebAssembly.instantiateStreaming(source, imports);
    return result.instance;
  }
  const result = await WebAssembly.instantiate(source, imports);
  return result.instance;
}

export async function init(
  input?: URL | string | Request | Response | BufferSource | WebAssembly.Module,
): Promise<void> {
  if (wasm) return;
  const source = await resolveWasmSource(input, 'zntc.wasm');

  let memory: WebAssembly.Memory;
  const imports = createWasiImports(() => memory);
  const instance = await instantiateWasm(source, imports);

  memory = instance.exports.memory as WebAssembly.Memory;
  wasm = instance.exports as unknown as WasmExports;
}

export function initSync(input: WebAssembly.Module | BufferSource): void {
  if (wasm) return;

  let memory: WebAssembly.Memory;
  const imports = createWasiImports(() => memory);

  const mod =
    input instanceof WebAssembly.Module
      ? input
      : new WebAssembly.Module(
          input instanceof ArrayBuffer ? input : ((input as ArrayBufferView).buffer as ArrayBuffer),
        );

  const instance = new WebAssembly.Instance(mod, imports);
  memory = instance.exports.memory as WebAssembly.Memory;
  wasm = instance.exports as unknown as WasmExports;
}

export function transpile(source: string, options: TranspileOptions = {}): TranspileResult {
  if (!wasm) {
    throw new Error('zntc-wasm: not initialized. Call init() or initSync() first.');
  }

  const [srcPtr, srcLen] = writeString(source);
  const [filePtr, fileLen] = options.filename ? writeString(options.filename) : [0, 0];
  const optsJson = buildOptionsJson(options, targetToUnsupported(options.target));
  const [optsPtr, optsLen] = writeString(optsJson);

  try {
    const packed = wasm.transpile(srcPtr, srcLen, filePtr, fileLen, optsPtr, optsLen);

    const { ptr: outPtr, len: outLen } = unpackResult(packed);

    // tsc 호환: 시맨틱 에러는 code와 함께 반환되므로 성공 경로에서도 확인.
    // 핫패스(에러 없음)에서는 get_error_len 한 번만 호출 — 0이면 ptr/readString 스킵.
    const errLen = wasm.get_error_len();
    const errMsg = errLen === 0 ? '' : readString(wasm.get_error_ptr(), errLen);

    // outPtr=0 은 두 가지 의미를 갖는다:
    //   1. 빈 출력 성공 (type-only 파일, 빈 입력 등) — outLen=0, errLen=0
    //   2. 에러 (파싱/시맨틱 실패) — errLen>0
    // 빈 출력은 errors 없이 code=""로 반환하고, 에러 경로에서만 throw한다.
    if (outPtr === 0) {
      if (outLen === 0 && errLen === 0) return { code: '' };
      throw new Error(`zntc-wasm: ${errMsg || 'unknown error'}`);
    }

    const raw = readString(outPtr, outLen);
    wasm.dealloc(outPtr, outLen);

    const nullIdx = options.sourcemap ? raw.indexOf('\0') : -1;
    const result: TranspileResult =
      nullIdx !== -1 ? { code: raw.slice(0, nullIdx), map: raw.slice(nullIdx + 1) } : { code: raw };

    if (errMsg) result.errors = errMsg;
    return result;
  } finally {
    wasm.dealloc(srcPtr, srcLen);
    if (filePtr) wasm.dealloc(filePtr, fileLen);
    wasm.dealloc(optsPtr, optsLen);
  }
}

// ─── Bundler (#1885 Phase 2) ───
//
// 별도 wasm instance (zntc-bundler.wasm, wasm32-wasi + threads). transpile-only
// (zntc.wasm) 와 격리 — bundler 는 SharedArrayBuffer 필요 (COOP/COEP 헤더).

/// `zntc_fs.listDir` ABI 의 kind 코드 (fs.zig 의 EntryKind 와 동기).
const VFS_KIND_FILE = 0;
const VFS_KIND_DIRECTORY = 1;

/// `listDir` 한 항목. name 은 디렉토리 바로 아래 이름 (경로 아님).
export interface VfsDirEntry {
  name: string;
  kind: number;
}

/// 디렉토리 경로 → 자식 경로가 가져야 할 접두사. 루트(`/`) 와 cwd 표기(`.`, ``) 는
/// 접두사가 각각 `/` 와 빈 문자열이라 별도 처리한다.
function dirPrefix(dir: string): string {
  if (dir === '' || dir === '.') return '';
  const trimmed = dir.endsWith('/') && dir.length > 1 ? dir.slice(0, -1) : dir;
  if (trimmed === '/') return '/';
  if (trimmed === '.') return '';
  return `${trimmed}/`;
}

/// Host 가 제공하는 in-memory file system. bundler 가 fs syscall 시 host JS callback
/// 으로 위임 (zntc_fs imports). path → bytes 매핑.
export class VirtualFileSystem {
  private files = new Map<string, Uint8Array>();

  set(path: string, content: string | Uint8Array): void {
    const bytes = typeof content === 'string' ? encoder.encode(content) : content;
    this.files.set(path, bytes);
  }

  get(path: string): Uint8Array | undefined {
    return this.files.get(path);
  }

  has(path: string): boolean {
    return this.files.has(path);
  }

  delete(path: string): boolean {
    return this.files.delete(path);
  }

  paths(): IterableIterator<string> {
    return this.files.keys();
  }

  /// `dir` 이 (등록된 경로들이 함의하는) 디렉토리인지. VFS 는 파일만 등록하므로
  /// 디렉토리는 경로 접두사로만 존재한다 — `access` / `statFile` / `realpath` 가
  /// 디렉토리를 "없음" 으로 답하지 않게 하는 판정 (#4645).
  isDir(dir: string): boolean {
    const prefix = dirPrefix(dir);
    if (prefix.length === 0) return true; // cwd 표기 (`.` / ``) 는 항상 존재
    for (const path of this.paths()) {
      if (path.startsWith(prefix)) return true;
    }
    return false;
  }

  /// `dir` 바로 아래 항목 목록. bundler 의 모듈 해석이 이 결과만 보고 후보 파일의
  /// 존재를 판정하므로 (`zntc_fs.listDir` → resolver 의 DirEntryCache), 등록된 경로에서
  /// 중간 디렉토리를 합성해 돌려준다. 존재하지 않는 디렉토리는 `null` (#4645).
  ///
  /// lazy VFS (네트워크/IndexedDB 등) 를 쓰려면 이 메서드를 override 하면 된다.
  listDir(dir: string): VfsDirEntry[] | null {
    const prefix = dirPrefix(dir);
    const files: string[] = [];
    const dirs = new Set<string>();
    for (const path of this.paths()) {
      if (prefix.length > 0 && !path.startsWith(prefix)) continue;
      const rest = path.slice(prefix.length);
      if (rest.length === 0) continue;
      const slash = rest.indexOf('/');
      if (slash === -1) files.push(rest);
      else if (slash > 0) dirs.add(rest.slice(0, slash));
    }
    if (files.length === 0 && dirs.size === 0) return null;
    const entries: VfsDirEntry[] = files.map((name) => ({ name, kind: VFS_KIND_FILE }));
    for (const name of dirs) entries.push({ name, kind: VFS_KIND_DIRECTORY });
    return entries;
  }

  size(): number {
    return this.files.size;
  }

  clear(): void {
    this.files.clear();
  }
}

interface BundlerExports {
  alloc(len: number): number;
  dealloc(ptr: number, len: number): void;
  bundler_version(): number;
  /// 단일 파일 번들 코드 반환. 0 = error 또는 빈 출력.
  /// optionsJsonPtr=0 이면 기본 옵션 (esm/browser).
  build(
    entryPathPtr: number,
    entryPathLen: number,
    optionsJsonPtr: number,
    optionsJsonLen: number,
  ): bigint;
  /// multi-output 번들 결과를 JSON 배열 (`[{"path","code"}, ...]`) 로 반환.
  /// code splitting / preserve modules 시 multi-chunk, 그 외엔 단일 chunk wrap.
  build_chunks(
    entryPathPtr: number,
    entryPathLen: number,
    optionsJsonPtr: number,
    optionsJsonLen: number,
  ): bigint;
  /// 직전 build/build_chunks 가 0 반환했을 때 호출 — 의미 있는 에러 메시지 반환.
  /// 0 = no error. 결과 ptr/len 은 wasm 내부 buffer (caller 가 dealloc 호출 금지).
  last_error_message_get(): bigint;
}

let bundler: BundlerExports | null = null;
let bundlerMemory: WebAssembly.Memory | null = null;
let bundlerVfs: VirtualFileSystem | null = null;

function readBundlerString(ptr: number, len: number): string {
  // 0.16: single-threaded wasm 이라 bundlerMemory 는 일반 ArrayBuffer. .slice() 는
  // shared/non-shared 무관하게 안전(복사본 decode) — 기존 동작 유지.
  const view = new Uint8Array(bundlerMemory!.buffer, ptr >>> 0, len >>> 0);
  return decoder.decode(view.slice());
}

/// host 가 wasm 메모리에 buffer 확보 + 데이터 복사 → packed (ptr<<32 | len) 반환.
/// 0 = error sentinel (alloc 실패 또는 미존재).
function packBytes(data: Uint8Array): bigint {
  if (!bundler || !bundlerMemory) return 0n;
  const ptr = bundler.alloc(data.length) >>> 0;
  if (ptr === 0) return 0n;
  new Uint8Array(bundlerMemory.buffer, ptr, data.length).set(data);
  return (BigInt(ptr) << 32n) | BigInt(data.length);
}

function createBundlerImports(memory: () => WebAssembly.Memory) {
  const wasi = createWasiImports(memory);
  return {
    ...wasi,
    zntc_fs: {
      readFile(pathPtr: number, pathLen: number, maxBytes: number): bigint {
        const path = readBundlerString(pathPtr, pathLen);
        const data = bundlerVfs?.get(path);
        // Zig passes an exclusive u32 byte limit as a signed WebAssembly i32.
        const limit = maxBytes >>> 0;
        if (!data || data.byteLength >= limit) return 0n;
        return packBytes(data);
      },

      statFile(
        pathPtr: number,
        pathLen: number,
        outSize: number,
        outKind: number,
        outMtimeLo: number,
        outMtimeHi: number,
      ): number {
        const path = readBundlerString(pathPtr, pathLen);
        const data = bundlerVfs?.get(path);
        // 파일이 아니면 디렉토리 여부까지 본다 — resolver 의 dirExists 가 stat 로
        // 내려오는 경로 (dir_cache 미주입) 에서 디렉토리가 사라지지 않도록.
        const isDir = !data && (bundlerVfs?.isDir(path) ?? false);
        if (!data && !isDir) return 1; // NotFound
        const view = new DataView(bundlerMemory!.buffer);
        view.setBigUint64(outSize >>> 0, BigInt(data?.length ?? 0), true);
        new Uint8Array(bundlerMemory!.buffer, outKind >>> 0, 1)[0] = isDir
          ? VFS_KIND_DIRECTORY
          : VFS_KIND_FILE;
        view.setBigUint64(outMtimeLo >>> 0, 0n, true);
        view.setBigUint64(outMtimeHi >>> 0, 0n, true);
        return 0; // ok
      },

      access(pathPtr: number, pathLen: number): number {
        const path = readBundlerString(pathPtr, pathLen);
        if (!bundlerVfs) return 1;
        return bundlerVfs.has(path) || bundlerVfs.isDir(path) ? 0 : 1;
      },

      realpath(pathPtr: number, pathLen: number): bigint {
        const path = readBundlerString(pathPtr, pathLen);
        if (!bundlerVfs) return 0n;
        if (!bundlerVfs.has(path) && !bundlerVfs.isDir(path)) return 0n;
        // VFS 는 symlink 없음 — identity.
        return packBytes(encoder.encode(path));
      },

      listDir(pathPtr: number, pathLen: number): bigint {
        const path = readBundlerString(pathPtr, pathLen);
        const entries = bundlerVfs?.listDir(path);
        // 0 = 디렉토리 없음. Zig 쪽은 NotFound 로 받아 negative 캐시한다.
        if (!entries || entries.length === 0) return 0n;
        return packBytes(encoder.encode(JSON.stringify(entries)));
      },

      hostFreeBytes(ptr: number, len: number): void {
        bundler?.dealloc(ptr, len);
      },
    },
  };
}

/// Bundler WASM (zntc-bundler.wasm) 초기화. transpile init 와 별도 instance.
/// vfs = host 가 제공하는 in-memory file system. bundler 가 fs syscall 시 위임.
export async function initBundler(
  vfs: VirtualFileSystem,
  input?: URL | string | Request | Response | BufferSource | WebAssembly.Module,
): Promise<void> {
  if (bundler) return;
  const source = await resolveWasmSource(input, 'zntc-bundler.wasm');

  // Zig 0.16: wasm-bundler 가 single-threaded(wasm32-wasi, no threads/shared)로 전환됨
  // (0.16 std 가 멀티스레드 wasm allocator/io 미지원). 모듈이 env.memory 를 NON-shared
  // 로 import 하므로 여기 memory 도 shared:false 여야 한다(shared 불일치 시 LinkError).
  // wasi-musl libc 가 stack/heap 위해 ~257 page 요구 — 1024 (64 MiB) initial 로 여유.
  // 65536 page = 4 GiB max (build.zig:max_memory 와 일치).
  const memory = new WebAssembly.Memory({
    initial: 1024,
    maximum: 65536,
  });

  const bundlerImports = createBundlerImports(() => memory);
  const imports: WebAssembly.Imports = {
    ...bundlerImports,
    env: { memory },
  };
  const instance = await instantiateWasm(source, imports);

  // ABI 7 silently omits Workers, binary assets and maps from build_chunks.
  // Check before installing the singleton so a caller can retry with the right binary.
  const exports = instance.exports as unknown as BundlerExports;
  const version = exports.bundler_version?.();
  if (version !== 8) {
    throw new Error(
      `zntc-wasm: expected bundler ABI 8, got ${version ?? 'no version'}. Load zntc-bundler.wasm from the same package.`,
    );
  }
  bundler = exports;
  bundlerMemory = memory;
  bundlerVfs = vfs;
}

/// Bundler ABI version. host 가 호환성 체크용.
export function bundlerVersion(): number {
  if (!bundler) {
    throw new Error('zntc-wasm: bundler not initialized. Call initBundler() first.');
  }
  return bundler.bundler_version();
}

export interface BundleResult {
  code: string;
  /** Additional files relative to the entry, including Workers, assets and requested maps. */
  files?: OutputChunk[];
}

/// build() / buildChunks() 가 받는 옵션. ZNTC bundler 의 BundleOptions subset.
export interface BundleOptionsInput {
  /// 출력 모듈 형식. 기본 "esm", 플랫폼이 "react-native" 이고 파일이 하나면 "iife".
  /// umd/amd 는 IIFE 계열 (함수 래퍼).
  format?: 'esm' | 'cjs' | 'iife' | 'umd' | 'amd';
  /// 타겟 플랫폼. 기본 "browser". import.meta polyfill / Node 빌트인 처리 등 영향.
  platform?: 'browser' | 'node' | 'neutral' | 'react-native';
  /// 외부 처리할 모듈 specifier 목록 (와일드카드 `*` 지원).
  external?: string[];
  /// minify shorthand — true 면 whitespace/identifiers/syntax 모두 활성화.
  /// 개별 옵션이 명시되면 그게 우선.
  minify?: boolean;
  minifyWhitespace?: boolean;
  minifyIdentifiers?: boolean;
  minifySyntax?: boolean;
  /// `buildChunks` 에서만 의미. true 면 dynamic import / 공유 모듈을 별도 chunk 로 분리.
  codeSplitting?: boolean;
  /// `buildChunks` 에서만 의미. true 면 모듈 1개 = 출력 1개 (rollup preserveModules).
  preserveModules?: boolean;
  // ─── transpile 계열 옵션 (각 모듈 transform 단계) ───
  /// ES 다운레벨링 타겟. JS 측에서 targetToUnsupported 로 unsupported bitmask 변환.
  target?: Target;
  /// 또는 직접 unsupported bitmask 지정 (target 보다 우선).
  unsupported?: number;
  jsx?: 'classic' | 'automatic' | 'automatic-dev';
  jsxFactory?: string;
  jsxFragment?: string;
  jsxImportSource?: string;
  flow?: boolean;
  jsxInJs?: boolean;
  experimentalDecorators?: boolean;
  emitDecoratorMetadata?: boolean;
  useDefineForClassFields?: boolean;
  charsetUtf8?: boolean;
  keepNames?: boolean;
  sourcemap?: boolean;
}

/// 옵션을 wasm 메모리에 JSON 으로 인코딩 + 복사. ptr=0/len=0 이면 옵션 미전달 의미.
/// caller 가 dealloc 책임. minify shorthand 는 여기서 펼쳐 wasm 측은 항상 개별 키만 봄.
/// target 은 unsupported bitmask 로 변환 (JS 측에서 처리해 wasm 의 매핑 부담 제거).
function encodeBundleOptions(options?: BundleOptionsInput): { ptr: number; len: number } {
  if (!options) return { ptr: 0, len: 0 };
  const expanded: BundleOptionsInput = { ...options };
  if (expanded.minify) {
    expanded.minifyWhitespace = expanded.minifyWhitespace ?? true;
    expanded.minifyIdentifiers = expanded.minifyIdentifiers ?? true;
    expanded.minifySyntax = expanded.minifySyntax ?? true;
  }
  delete expanded.minify;
  // target → unsupported bitmask. 명시적 unsupported 가 우선.
  if (expanded.target && expanded.unsupported == null) {
    const bits = targetToUnsupported(expanded.target);
    if (bits !== 0) expanded.unsupported = bits;
  }
  delete expanded.target;
  const optsBytes = encoder.encode(JSON.stringify(expanded));
  const ptr = bundler!.alloc(optsBytes.length) >>> 0;
  if (ptr === 0) throw new Error('zntc-wasm: bundler alloc failed');
  new Uint8Array(bundlerMemory!.buffer, ptr, optsBytes.length).set(optsBytes);
  return { ptr, len: optsBytes.length };
}

/// 직전 build / buildChunks 호출의 진단을 가져온다. 없으면 빈 문자열.
///
/// ⚠️ **`null` 이 아니어도 확인해야 한다.** 해석 불가 import 처럼 번들 자체는 만들어지지만
/// 에러 진단이 있는 경우가 있다 (그 지정자는 external 로 취급돼 출력에 남는다).
export function bundlerLastErrorMessage(): string {
  if (!bundler || !bundlerMemory) return '';
  const packed = bundler.last_error_message_get();
  if (packed === 0n) return '';
  const { ptr, len } = unpackResult(packed);
  return readBundlerString(ptr, len);
}

/// 단일 진입 코드와 부속 파일을 반환한다. 코드 분할·모듈 보존은 buildChunks() 전용.
/// 옵션 미전달 시 esm/browser 기본. 빈 출력 또는 실패 시 null.
/// 성공했더라도 진단이 있을 수 있으니 `bundlerLastErrorMessage()` 를 함께 확인할 것.
export function build(entryPath: string, options?: BundleOptionsInput): BundleResult | null {
  if (options?.codeSplitting || options?.preserveModules) {
    // A preserved dependency may precede the entry. Let the single-output ABI
    // reject a chunked result and keep the original diagnostic for invalid options.
    const code = invokeBundler('build', entryPath, options);
    return code === null ? null : { code };
  }
  const files = buildChunks(entryPath, options);
  if (!files?.length) return null;
  const [entry, ...extra] = files;
  if (entry.kind || entry.path !== 'bundle.js' || extra.some((file) => !file.kind)) {
    throw new Error('zntc-wasm: unexpected multi-chunk output. Use buildChunks() instead.');
  }
  return extra.length ? { code: entry.code, files: extra } : { code: entry.code };
}

/// Worker scripts and other files have paths relative to the emitted entry.
/// Binary data that cannot round-trip through UTF-8 uses base64.
export interface OutputChunk {
  path: string;
  code: string;
  kind?: 'asset' | 'sourcemap';
  encoding?: 'base64';
}

/// VFS entry path + 옵션으로 bundler 호출 후 multi-output 결과 반환.
/// JS 청크와 해당 소스맵, Worker와 자산을 출력 순서대로 반환한다.
/// 실패 시 null. 첫 항목이 진입 파일이라는 보장은 없다.
export function buildChunks(entryPath: string, options?: BundleOptionsInput): OutputChunk[] | null {
  const json = invokeBundler('build_chunks', entryPath, options);
  return json === null ? null : (JSON.parse(json) as OutputChunk[]);
}

function invokeBundler(
  mode: 'build' | 'build_chunks',
  entryPath: string,
  options?: BundleOptionsInput,
): string | null {
  if (!bundler || !bundlerMemory) {
    throw new Error('zntc-wasm: bundler not initialized. Call initBundler() first.');
  }

  const entryBytes = encoder.encode(entryPath);
  const entryPtr = bundler.alloc(entryBytes.length) >>> 0;
  if (entryPtr === 0) throw new Error('zntc-wasm: bundler alloc failed');
  new Uint8Array(bundlerMemory.buffer, entryPtr, entryBytes.length).set(entryBytes);

  let optsPtr = 0;
  let optsLen = 0;
  try {
    ({ ptr: optsPtr, len: optsLen } = encodeBundleOptions(options));
    const packed = bundler[mode](entryPtr, entryBytes.length, optsPtr, optsLen);
    if (packed === 0n) return null;

    const { ptr: outPtr, len: outLen } = unpackResult(packed);
    try {
      return readBundlerString(outPtr, outLen);
    } finally {
      bundler.dealloc(outPtr, outLen);
    }
  } finally {
    bundler.dealloc(entryPtr, entryBytes.length);
    if (optsPtr) bundler.dealloc(optsPtr, optsLen);
  }
}
