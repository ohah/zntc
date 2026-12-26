#!/usr/bin/env node
// Runs native tests with the thread sanitizer and prints every data race once.
// See "데이터 경쟁 찾기" in docs/TESTING.md.
//
//   node scripts/thread-sanitizer.mjs [--filter "workers that"] [--seconds 900] [--frames 6]
//
// Exits with 1 when there is a race, when a test fails and when the time is over.

import { spawnSync } from 'node:child_process';
import {
  closeSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { parseArgs } from 'node:util';

const { values: options } = parseArgs({
  options: {
    filter: { type: 'string', default: 'workers that' },
    seconds: { type: 'string', default: '900' },
    frames: { type: 'string', default: '6' },
    'cache-dir': { type: 'string' },
  },
});
// The runtime that comes with Zig reports no race in a copy of a whole struct or array. These stand
// in front of its functions and name both ranges.
const COPIES = `
typedef unsigned long size;
void __tsan_read_range(void *address, size length);
void __tsan_write_range(void *address, size length);
void *memmove(void *to, const void *from, size length);
void *memset(void *to, int byte, size length);
void *__tsan_memmove(void *to, const void *from, size length) {
  __tsan_read_range((void *)from, length);
  __tsan_write_range(to, length);
  return memmove(to, from, length);
}
void *__tsan_memcpy(void *to, const void *from, size length) { return __tsan_memmove(to, from, length); }
void *__tsan_memset(void *to, int byte, size length) {
  __tsan_write_range(to, length);
  return memset(to, byte, length);
}
`;

const root = resolve(import.meta.dirname, '..');
const dir = mkdtempSync(join(tmpdir(), 'zntc-tsan-'));
try {
  process.exitCode = run();
} finally {
  rmSync(dir, { recursive: true, force: true });
}

function run() {
  const binary = join(dir, 'tests');
  // In a place of its own, so that the next run finds the build in the cache.
  const cacheDir = resolve(root, options['cache-dir'] ?? '.zig-cache');
  const buildOptions = join(cacheDir, 'thread-sanitizer/build_options.zig');
  mkdirSync(dirname(buildOptions), { recursive: true });
  writeFileSync(buildOptions, 'pub const git_sha: []const u8 = "tsan";\n');
  const copies = join(dirname(buildOptions), 'copies.c');
  writeFileSync(copies, COPIES);
  const build = ['test', '--test-no-exec', '-fsanitize-thread', '-OReleaseSafe', '-lc'].concat(
    ['--cache-dir', cacheDir],
    [`-femit-bin=${binary}`, '--test-filter', options.filter],
    ['-cflags', '-fno-sanitize=all', '-fno-builtin', '--', copies],
    ['--dep', 'build_options', '-Mroot=src/root.zig', `-Mbuild_options=${buildOptions}`],
  );
  if (spawnSync('zig', build, { cwd: root, stdio: 'inherit' }).status !== 0) return 1;

  // The sanitizer's own lookup of names takes minutes on macOS, atos does all of them at once.
  const mac = process.platform === 'darwin';
  const log = join(dir, 'log');
  const output = openSync(log, 'w');
  const { status, signal } = spawnSync(binary, [], {
    cwd: root,
    stdio: ['ignore', output, output],
    timeout: Number(options.seconds) * 1000,
    env: {
      ...process.env,
      TSAN_OPTIONS: `halt_on_error=0 history_size=7 symbolize=${mac ? 0 : 1}`,
    },
  });
  closeSync(output);
  const text = readFileSync(log, 'utf8');
  const names = mac ? symbolize(binary, text) : new Map();

  const races = new Map();
  for (const report of text.split('WARNING: ThreadSanitizer: ').slice(1)) {
    const stacks = report
      .split('\n\n')
      .slice(0, 2)
      .map((block) => stackOf(block, names));
    const key = stacks.map((stack) => stack[1]).join();
    const known = races.get(key);
    if (known) known.count++;
    else races.set(key, { count: 1, stacks });
  }
  for (const { count, stacks } of races.values()) {
    console.log(`\n${count} times:\n${stacks.map((stack) => stack.join('\n    ')).join('\n')}`);
  }
  const passed = /All \d+ tests passed/.exec(text)?.[0];
  if (signal) console.log(`Stopped after ${options.seconds} seconds (${signal}).`);
  else if (!passed) console.log(`The tests failed (${status}):\n${text.slice(-2000)}`);
  console.log(`${passed ?? 'Not all tests ran'}, ${races.size} data races.`);
  return races.size === 0 && passed ? 0 : 1;
}

/** What the thread did, then where. */
function stackOf(block, names) {
  const lines = block.split('\n').map((line) => line.trim());
  const what = lines.find((line) => /^(Previous )?(atomic )?(read|write) of/i.test(line));
  const frames = lines
    .filter((line) => line.startsWith('#'))
    .slice(0, Number(options.frames))
    .map((line) => names.get(/\+(0x[0-9a-f]+)\)/.exec(line)?.[1]) ?? line);
  return [what ?? lines[0], ...frames];
}

function symbolize(binary, text) {
  const addresses = [
    ...new Set(Array.from(text.matchAll(/\+(0x[0-9a-f]+)\)/g), (match) => match[1])),
  ];
  const names = new Map();
  for (let i = 0; i < addresses.length; i += 200) {
    const part = addresses.slice(i, i + 200);
    const { stdout } = spawnSync('atos', ['-o', binary, '-l', '0x100000000', ...part], {
      encoding: 'utf8',
    });
    const lines = stdout.trim().split('\n');
    part.forEach((address, index) => names.set(address, lines[index]));
  }
  return names;
}
