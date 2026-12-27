# ZNTC - Zig Native Transpiler & Compiler

Zig로 작성하는 JS/TS/Flow 트랜스파일러 + 번들러 (SWC/oxc 수준 목표).
C NAPI 바인딩으로 Node.js/Bun에서 in-process 사용.
**설정/플러그인의 메인은 자체 `zntc.config.{ts,js,json}`** ([docs/CONFIG.md](./docs/CONFIG.md)).
Vite/Rollup 플러그인 어댑터는 **호환/마이그레이션 목적**(기존 생태계 재사용)일 뿐, 메인 표면이 아니다.

## Tech Stack
Zig 0.17.1 · C NAPI v8 (vendor/node-api-headers/) · Node.js 24+ / Bun 1.3+ · mise · `zig build`

## Documentation
- [docs/USAGE.md](./docs/USAGE.md) — CLI 실행법, `@zntc/core` JS API, 플랫폼/watch/ES 타겟/CSS 동작 포인트
- [docs/CONFIG.md](./docs/CONFIG.md) — `zntc.config.{ts,js,json}` / `tsconfig` / `.env` / CLI flag 우선순위·머지·함수형 config·conflict 예시
- [docs/STRUCTURE.md](./docs/STRUCTURE.md) — 디렉토리 구조
- [docs/ARCHITECTURE.md](./docs/ARCHITECTURE.md) — 파이프라인 아키텍처
- [docs/ROADMAP.md](./docs/ROADMAP.md) — Phase 현황, 성능, 미지원, 기술부채
- [docs/TESTING.md](./docs/TESTING.md) — Test262, 유닛/통합/스모크 테스트
- [docs/RELEASE_STRATEGY.md](./docs/RELEASE_STRATEGY.md) — lockstep version / semver 의미 / 0.x 정책 / cadence / 채널 / main 반영 절차
- [docs/PUBLISH.md](./docs/PUBLISH.md) — release 실행 절차 (pre-release-check, release.ts, changesets)
- [docs/BUNDLER.md](./docs/BUNDLER.md), [docs/PLUGINS.md](./docs/PLUGINS.md), [docs/HMR.md](./docs/HMR.md), [docs/DECISIONS.md](./docs/DECISIONS.md), [docs/FLOW.md](./docs/FLOW.md), [docs/DEBUG.md](./docs/DEBUG.md), [docs/INVARIANTS.md](./docs/INVARIANTS.md)
- [docs/BACKLOG.md](./docs/BACKLOG.md), [docs/AST_PLUGINS.md](./docs/AST_PLUGINS.md) (미해결 버그는 GitHub Issues)
- CLI 옵션 전체: `zntc --help` / JS API 구현: `packages/core/index.ts`

## Development Workflow
1. 한 커밋에는 한 가지 변경을 담는다. 제목은 `feat(lexer): add numeric literal tokenization` 형식으로 쓴다.
2. 독립 작업은 서브에이전트로 병렬 진행한다. 필요하면 로컬 브랜치나 워크트리에서 작업을 분리한다.
3. **기본 절차는 전체 테스트 통과 후 PR 없이 `main`에 직접 푸시하는 것이다.** 최신 `origin/main` 위에 변경을 모으고, 푸시할 커밋에서 [테스트](./docs/TESTING.md)와 포맷·린트·번들러 경계 검사를 실행한다.
4. 검증한 커밋을 `git push origin HEAD:main`으로 푸시하고 원격 `main`의 커밋을 확인한다. 원격이 앞서면 변경을 다시 통합하고 재검증한다. `main`에 강제 푸시하지 않는다.
5. 사용자가 명시적으로 요청할 때만 PR을 만든다. 이때 `gh pr create`에 `--label`과 `--assignee`를 지정한다. PR 제목은 커밋 제목 형식을 따르고, PR 본문·GitHub 댓글·리뷰 답변은 한국어로 쓴다.
6. Zig 초보자도 이해할 수 있게 설명한다.

## Memory ownership
- **Arena 안 리소스는 개별 deinit 금지**. `arena_alloc`으로 만든 `DynamicBitSet`/`ArrayList` 등은 `arena.deinit()`이 일괄 해제. 개별 `defer X.deinit()`을 함께 걸면 `arena.deinit()` 이후에 실행되어 해제된 메모리 접근 → segfault (#1287).
- 성공 경로에서 `arena.deinit()`을 명시 호출하지 말 것. `defer arena.deinit()` 하나로 충분.
- `errdefer arena.deinit()`만 쓰고 성공 경로는 따로 관리하는 패턴은 위험 — defer 순서 실수 유발.

## References
Bun (src/js_parser.zig, js_lexer.zig) · oxc · SWC · esbuild · Hermes (Flow) · Metro (RN) · TypeScript · Test262 · tc39.es/ecma262
