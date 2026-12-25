import { describe, expect, test } from 'bun:test';

import { isForeignOrigin, isPrivatePath } from './access.ts';

describe('isForeignOrigin', () => {
  test('apps, tools of this machine and the DevTools may use the server', () => {
    for (const origin of [
      undefined,
      'http://localhost:8081',
      'https://localhost:3000',
      'http://127.0.0.1:8081',
      'http://[::1]:8081',
      'http://10.0.0.2:8081',
      'devtools://devtools',
    ]) {
      expect(isForeignOrigin(origin, '10.0.0.2')).toBe(false);
    }
  });

  test('websites may not', () => {
    for (const origin of [
      '',
      'null',
      'https://evil.example',
      'http://localhost.evil.example:8081',
      'http://evil.example/localhost:',
      'chrome-extension://localhost',
      'http://10.0.0.3:8081',
    ]) {
      expect(isForeignOrigin(origin, '10.0.0.2')).toBe(true);
    }
    // Listening on every interface is not a name.
    expect(isForeignOrigin('https://evil.example', '')).toBe(true);
  });
});

test('isPrivatePath looks at every part of the path', () => {
  for (const path of [
    '.env',
    'a/.ENV.local.png',
    '.env. .',
    '.git/x.png',
    'x/Server.Key',
    'a.pem',
    'zntc.config.json',
  ]) {
    expect(isPrivatePath(path)).toBe(true);
  }
  for (const path of ['', 'env.png', '.environment', '.gitignore', '.github/x.png', 'keys/a.png']) {
    expect(isPrivatePath(path)).toBe(false);
  }
});
