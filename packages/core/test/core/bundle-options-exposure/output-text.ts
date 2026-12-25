import {
  buildSync,
  describe,
  expect,
  join,
  mkdtempSync,
  rmSync,
  test,
  tmpdir,
  writeFileSync,
} from '../helpers';

describe('BundleOptions: 전체 옵션 노출 > output text', () => {
  test('asciiOnly / quotes 는 번들러가 붙이는 코드까지 적용된다', () => {
    const dir = mkdtempSync(join(tmpdir(), 'zntc-output-text-'));
    try {
      writeFileSync(join(dir, 'entry.js'), 'const 값 = require("./값.cjs");\nexport { 값 };\n');
      writeFileSync(join(dir, '값.cjs'), "module.exports = '한';\n");
      const entryPoints = [join(dir, 'entry.js')];
      const plain = buildSync({ entryPoints, format: 'cjs' }).outputFiles[0].text;
      expect(plain).toContain('"한"');
      const text = buildSync({
        entryPoints,
        format: 'cjs',
        asciiOnly: true,
        quotes: 'single',
      }).outputFiles[0].text;
      expect(text).toContain("'\\ud55c'");
      expect(text).not.toMatch(/\P{ASCII}|"/u);
      const kept = buildSync({ entryPoints, format: 'cjs', quotes: 'preserve' }).outputFiles[0]
        .text;
      expect(kept).toContain("'한'");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
