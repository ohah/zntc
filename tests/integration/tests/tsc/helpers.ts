import { createFixture, runZntc } from '../helpers';
import { expect } from 'bun:test';

export async function expectPass(code: string, flags: string[] = []) {
  const fixture = await createFixture({ 'input.ts': code });
  try {
    const result = await runZntc([...flags, `${fixture.dir}/input.ts`]);

    // 실패한 빌드의 출력도 비어 있어, 확인하지 않으면 "타입만 있는 파일" 과 구별되지 않는다.
    expect(result.exitCode, result.stderr).toBe(0);
    // 스냅샷: 출력이 변하면 회귀 감지 (빈 출력도 유효 — 타입 선언만 있는 경우)
    expect(result.stdout).toMatchSnapshot();
  } finally {
    await fixture.cleanup();
  }
}

export async function expectError(code: string, flags: string[] = []) {
  const fixture = await createFixture({ 'input.ts': code });
  try {
    const result = await runZntc([...flags, `${fixture.dir}/input.ts`]);
    const hasError = result.exitCode !== 0 || result.stderr.includes('error');
    expect(hasError).toBe(true);
  } finally {
    await fixture.cleanup();
  }
}
