import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

import { isPrivatePath, PRIVATE_NAMES } from './private-path.ts';

test('isPrivatePath looks at every part of the path', () => {
  for (const path of [
    '.env',
    'a/.ENV.local.png',
    '.env. .',
    '.env:stream',
    '.git/x.png',
    'a\\.npmrc',
    '.envrc',
    '.yarnrc.yml',
    'x/Server.Key',
    'a.pem',
    'zntc.config.json',
  ]) {
    expect(isPrivatePath(path), path).toBe(true);
  }
  for (const path of ['', 'env.png', '.environment', '.gitignore', '.github/x.png', 'keys/a.png']) {
    expect(isPrivatePath(path), path).toBe(false);
  }
});

test('the native server keeps the same files private', () => {
  const access = readFileSync(join(import.meta.dir, '../../../src/server/access.zig'), 'utf8');
  const rule = access.slice(access.indexOf('pub fn isPrivate('));
  const [whole, start, end] = Array.from(rule.matchAll(/\[_\]\[\]const u8\{([^}]*)\}/g), (list) =>
    Array.from(list[1].matchAll(/"([^"]*)"/g), (name) => name[1]),
  );
  expect({ whole, start, end }).toEqual(PRIVATE_NAMES);
});
