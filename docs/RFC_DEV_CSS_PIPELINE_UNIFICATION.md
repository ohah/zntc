# RFC: dev CSS pipeline 통일 — cssPlugin vs dev-controller 역할 정리

상태: **재설계 필요 (PR-3a revert + A-1 회수)** · 분류: XL · 선행: #2538 4-4 PR-3a (revert #3838), PR-3b attempt, A-1 attempt
관련: `project_2538_4_4_in_progress` · Vite resolvePlugins · `feedback_race_dont_mitigate`

## 0. 변경 이력

| Rev | 시점 | 변화 |
|---|---|---|
| v1 | 초안 | PR-3b verify 4 finding 정리 + 옵션 A/B/C 비교. 권장 A + 6-단계 sub-PR |
| v2 | A-1 attempt 후 | **A-1 PR /code-review max 가 새 finding #4 발견 → PR-3a 자체가 dead code 확정**. 옵션 A 의 전제 (cssPlugin 이 build path 에서 동작) 가 무효. RFC 재설계 필요. 옵션 A/B/C 모두 sync/async dispatcher 충돌 미고려 |

## 1. 배경 (PR-3b attempt)

#2538 4-4 PR-3a (fb2b04af, **revert #3838**) 는 `zntc build --app` 가 사용자 explicit plugin 없어도 `@zntc/web/css` 를 자동 prepend 하도록 함 (Vite `vite:css` 패턴). PR-3b 는 같은 패턴을 `zntc dev` (runAppDev → runServe) 로 확장 시도. `/code-review max` Phase 2 verify 에서 **4개 CONFIRMED finding**:

| # | 위치 | 영향 |
|---|---|---|
| **1** | `zntc.mjs:1936, 2146` — graphChanged / sass-rebuild 의 `runBundle(opts, config)` 가 cssPlugin 미전달 | cold-start vs rebuild 사이 plugin drift |
| **2** | dev-controller `prepare()` 가 이미 tempRoot 의 모든 `.css` 에 PostCSS 처리 + cssPlugin onLoad 가 같은 파일에 또 처리 | **PR-3b 신규 회귀 — `zntc dev` + postcss config 모든 사용자에게 PostCSS 이중처리** |
| **3** | `css/index.ts:78` 가 `process.env.NODE_ENV` / `process.cwd()`, dev-controller 가 `configEnv.mode` / `root` | monorepo + `--mode staging` 에서 postcss config env divergence |
| **4** | `resolveAppPlugins` 가 dedup 안 함 (PR-3a 부터) | 사용자가 `css({...})` 명시해도 default 또 prepend |

v1 RFC 는 #2 를 근본 차단으로 보고 dev-controller 슬림화 (옵션 A) 권장. 하지만 v2 가 더 큰 문제 발견.

## 1.5. A-1 attempt 의 추가 finding (v2 추가)

A-1 (옵션 A 첫 sub-PR — cssPlugin filter 확장 + module CSS 처리) 시도 중 `/code-review max` 가 **PR-3a 자체를 무효화하는 finding #4** 발견:

> **`buildAppSync` (`packages/core/index.ts:2780`) 가 sync dispatcher 강제** — `resolveDispatcher(opts, 'sync')` → `driveDispatchSync`. async function 인 cssOnLoad (`packages/web/src/css/index.ts:71-126`, async arrow) 가 Promise 반환 → 즉시 `syncPluginPromiseFailure` (`packages/core/index.ts:2206-2225`) 로 plugin failure 변환. = **PR-3a 의 default cssPlugin 이 `zntc build app` 의 native path 에서 dead code**.
>
> PostCSS 가 실제로 작동하는 이유 = `prepareAppCssPipelineRoot` (`dev-controller.ts:267`) 가 tempRoot 의 .css 를 별도로 PostCSS 처리해 결과를 `buildAppSync` 가 read. 통합테스트 `[postcss] processed 1 CSS file` 단언의 출처도 dev-controller path (`packages/web/src/style/postcss.ts:73`) — cssPlugin 동작과 무관.

A-1 attempt 의 추가 architectural finding (활성화 시 발화):
- **a1-#1** proxy 의 `./X.module.zntc.css` import 는 source tree 옆 resolve, emitFile asset 은 outdir → 다른 namespace. A-3 활성 시 빌드 실패
- **a1-#3** 다른 dir 의 같은 basename `.module.css` → outdir 의 같은 파일에 emit → silent overwrite
- **a1-#2** `mapping = {}` prototype shadowing (`.constructor`/`.toString` class 시 매핑 누락 + CSS garbage) — css-modules.ts:236-241 도 사전 존재
- **a1-#5** `options.root ?? process.cwd()` → cwd 의존 hash → scoped class name 비결정적

**결정**: PR-3a revert (#3838) + A-1 attempt 회수 (branch 폐기) + #3837 hot-fix (resolveAppPlugins dedup) close.

v1 RFC 의 옵션 A/B/C 는 모두 sync/async dispatcher 충돌 미고려 → **v2 부터 재설계의 핵심 axis 는 sync/async dispatcher**.

## 1.6. v2-A (D1a 구현 시도) 의 회귀 — v3 추가

PR #3839 (**closed, unmerged**) 가 v2-A D1a (`runAppBuild` 가 async `buildApp` 호출 + Zig 측 `napiBuildApp` 진입점 신설) 구현 시도. CI + local 재현으로 **명확한 회귀** 발견:

**증상** (Tailwind v4 fixture 로 재현):
- main baseline (PR-3a revert + JS only, Zig 미적용): `[postcss] processed 1 CSS file(s)` 정상 + `n.buildApp is not a function` (예상, native 미구현)
- v2-A (Zig + JS 다 적용): `[postcss] processed 1 CSS file(s)` 정상 + **native bundler 가 raw `@import "tailwindcss";` 를 받아 JS parser 로 시도 → `parse_error` → BundleFailed**

CI 실패 카테고리 (`gh pr checks 3839`): Release Build (windows ReleaseFast/Safe/Small) + E2E Tests + NAPI Build & Test (ubuntu/macos) — 6 카테고리. `Integration Tests (ubuntu/macos)` 는 둘 다 pass (CI fixture 와 local fixture 의 PostCSS 의존성 차이 가능). local 재현 결과 동일 BundleFailed 패턴 → 본질적 회귀.

**가능한 근본 원인** (추가 조사 필요 — 가설 우선순위 v3 갱신):
- **(우선)** async `buildApp` 의 옵션 파싱이 `buildAppSync` 와 미세 mirror drift — 예: mode/define/jsx 옵션 누락 → 다른 분기 진입. v2-A PR 본문 follow-up "prepareAppNapiOptions 공통 helper 추출" 이 정확히 이 위험 지적
- prepare 와 buildApp 의 root path 처리 미세 차이
- worker thread fs cache (POSIX 무관일 수 있으나 검증 필요)
- ~~prepare 가 PostCSS 결과를 별도 객체 반환~~ — dev-controller.ts:267-406 확인 결과 prepare 는 (a) tempRoot 에 in-place write + (b) AppCssPipelineResult 반환 둘 다. async caller 도 fs view 동일 — 가설 무효

**결정**: v2-A revert. D1a 단순 구현이 회귀 → 대안 design 검토.

### 대안 design 후보 (v3)

| 대안 | 설명 | 비용 | trade-off |
|---|---|---|---|
| **D1a' — prepare 결과 명시 전달** | `prepareAppCssPipelineRoot` 가 결과를 explicit hash/manifest 로 반환. `buildApp` 가 그것을 namedArg 로 받아 worker thread 에서 fs view 보정. async worker 에서도 동일 결과 보장 | M+ — prepare API 변경 + buildApp 옵션 확장 + native side 동기화 |
| **D1d — sync+async variant** | 기존 `buildAppSync` 유지 + 새 `buildApp` async = sync 의 thin wrapper (정확한 same call, 단 Promise 로 wrap). worker thread 사용 안 함. CLI 만 새 async path. plugin 의 async hook 은 caller 측에서 await 후 sync dispatcher 로 main thread blocking — sync dispatcher × async hook 충돌 여전 미해결 | S — wrapper 만. 단 핵심 문제 (PR-3a dead-code 원인) 해결 못 함 — design 무효 |
| **D1a'' — buildAppSync 호출 path 안에 plugin pre-warm** | `runAppBuild` 가 prepare 후, plugin 의 async hook 을 별도 pass (예: PostCSS 호출 main thread async) 로 실행해 결과를 tempRoot 에 commit. 그 후 buildAppSync 호출 — sync dispatcher 안전 | L — 새 pre-warm 단계 + plugin 의 async hook 우회 호출 protocol |
| **D1c — cssOnLoad sync 강제 + caller 측 async pre-warm** | cssPlugin 의 onLoad 가 sync 만 (PostCSS sync 호출만 — async plugin 없을 때만 동작). PostCSS 의 async 처리는 사용자가 `runAppBuild` 호출 전 별도 단계로 | S — cssPlugin 단순화. 단 async plugin 사용자 (tailwind v4 등) 미지원 |

D1a' 가 가장 정합 (worker thread 가 prepare 결과를 명시 받음 — fs side-effect 의존 제거). 단 native side 변경 더 큼. 구현 spike 필요.

## 2. 핵심 문제 — sass→postcss→css-modules invariant

`dev-controller.ts:351-357` 주석 (통합테스트 `Sass output flows through PostCSS before CSS Modules scoping` 이 가드):

```
파이프라인 순서 (유지 필수):
 1. Sass: *.scss/.sass → *.css (.module.scss 면 .module.css 가 새로 생김)
 2. PostCSS: 모든 *.css 에 변환 적용 (Tailwind 등이 @apply 같은 룰 주입)
 3. CSS Modules: postcss 가 주입한 .injected 같은 selector 까지 scoping
순서가 바뀌면 postcss 가 추가한 selector 가 scoped 안 되거나 sass 미컴파일 상태로
postcss 가 돌아 깨진다.
```

cssPlugin onLoad 의 filter 는 `(?<!\.module)\.css$` — module CSS 는 건너뜀. 따라서 단순 "dev-controller 의 postcss 단계만 제거 + cssPlugin 이 모든 .css 담당" 은:

- `*.module.css` → CSS Modules 입력에서 PostCSS 결과 사라짐 → Tailwind `@apply` 가 module CSS 안에서 작동 안 함
- `.module.scss` 의 sass output → 마찬가지

Vite 와 ZNTC 의 본질적 차이:
- **Vite**: `vite:css` 가 dev/build 양쪽의 **유일한** CSS 처리자. sass/css-modules/postcss 전부 한 plugin 안.
- **ZNTC**: dev 에 별도 dev-controller pipeline 이 sass/css-modules/postcss 를 sequencing. cssPlugin 은 build 의 단일 처리자였으나 dev path 진입 시 dev-controller 와 책임 중첩.

= PR-3b 의 "Vite 식 dev/build 통일" 은 dev-controller 의 존재 자체를 재검토하지 않으면 달성 불가.

## 3. 재설계 핵심 axis — dispatcher mode

v1 옵션 A/B/C 는 모두 cssPlugin 이 `buildAppSync` 안에서 정상 호출된다는 잘못된 가정. 실은 sync dispatcher 에서 async onLoad = dead. **dispatcher mode 결정이 모든 옵션의 선행 조건**.

### Axis 1 — buildAppSync 가 async hook 을 허용할까?

> ⚠️ **v3 갱신**: 본 표의 **D1a 권장은 v2-A 시도 (PR #3839, closed unmerged) 의 회귀로 폐기**. §1.6 참조. 권장은 **D1a''** (caller-side pre-warm) 로 이동. 후속 PR 은 D1a 단순 구현 재시도 금지.

| 옵션 | 설명 | 비용 | 상태 |
|---|---|---|---|
| **D1a** | `runAppBuild` 가 async `build` 호출로 전환. `buildAppSync` 는 thin sync wrapper 유지 | M — caller 만 변경 | **회귀 발생 (v2-A 시도). 재시도 금지** — §1.6 의 D1a' / D1a'' 로 대체 |
| **D1a'** | prepare 결과를 explicit hash/manifest 로 반환, buildApp 가 받아 worker thread 에서 fs view 보정 | M+ — prepare API 변경 + native side 동기화 | spike 필요 (reference 번들러에 패턴 없음 — Vite/esbuild 둘 다 main thread 만) |
| **D1a''** (Recommended) | caller-side pre-warm — `runAppBuild` 가 prepare 후 plugin 의 async hook (PostCSS 등) 을 main thread 에서 미리 실행해 결과를 tempRoot 에 commit, 그 후 `buildAppSync` (sync) 호출. sync dispatcher × async hook 충돌 회피 | L — pre-warm 단계 추가. plugin 의 async hook 우회 호출 protocol 필요 | **reference 정합** — Vite/esbuild 가 사실상 같은 패턴 (main thread async pre-process → sync bundle) |
| **D1b** | `buildAppSync` 내부에서 async hook wait — Node JS single-thread 위반, deadlock 확실 | **Infeasible** | dismissed |
| **D1c** | `cssOnLoad` 를 sync 로 — PostCSS sync. tailwind v4 등 async plugin 미지원 | S | 실용성 매우 낮음 |
| **D1d** | sync/async 두 cssPlugin variant — caller 가 dispatcher mode 에 맞춰 선택 | M — factory 2개 + caller 가 dispatcher 선택 명시 | 사용자 cognitive load 큼. 단 D1a''/D1a' 보다 작은 surface 일 수 있음 — fallback 후보로 유지 |

**v3 권장 = D1a''** (caller-side pre-warm). v2-A 의 worker thread 모델 회귀 회피 + Vite/esbuild reference 정합.

### Axis 2 — cssPlugin 의 CSS Modules 처리 모델 (a1 finding 들 흡수)

A-1 attempt 에서 발견된 architectural flaw 들 (proxy import path vs emit path namespace, basename collision, prototype shadowing, cwd-leak):

| 옵션 | 설명 | a1 finding 해결 | 실현성 |
|---|---|---|---|
| **D2a** (장기 목표) | Vite/esbuild 식 onResolve 로 `.module.css` 를 virtual id namespace 로 변환 + 두 번째 onLoad 가 그 virtual id 에서 scoped CSS 반환. proxy 가 그 virtual id 를 import | a1-#1 ✅, a1-#3 ✅, a1-#5 (root 명시로 해결) | **선행 조건 미충족** — `packages/core/index.ts` 의 plugin onResolve/onLoad 가 filter-only (regex on path). namespace 필드 부재. namespace infra 추가가 별도 epic (XL) |
| **D2b** (Recommended) | emitFile 의 fileName 을 `cssModuleGeneratedCssPath(args.path)` (절대경로 또는 source-tree relative) 로 변경 + EmitStore 가 절대/relative 받도록. proxy 의 `./X.module.zntc.css` import 가 그 source tree 위치에 resolve | a1-#1 ✅ (proxy resolve 가능), a1-#3 ✅ (각 dir 별 다른 file), a1-#5 별도 fix | **today's filter-only plugin 모델 위에서 즉시 구현 가능** |
| **D2c** | proxy 안에 scoped CSS 를 inline import (`import 'data:text/css;base64,...'` 또는 side-effect import) | 복잡, base64 size 부담 | 비효율 |

**잠정 권장 = D2b (절대경로 emit)**. D2a 는 plugin namespace infra 별도 epic 의존 → v2-B 에서 D2b 채택, D2a 는 future work 로 분리. ZTS plugin types 확인: `packages/core/index.ts` 의 onResolve/onLoad 가 `{filter: RegExp}` 만 — namespace 필드 없음.

### Axis 3 — dev-controller 의 책임 분리 (v1 옵션 A/B/C 표 inline)

v1 §3 옵션을 v2 self-contained 로 inline (v1 commit ccdd9991 참조 없이 v2 만으로 판단 가능):

| 옵션 | 설명 | Pros | Cons |
|---|---|---|---|
| **A** | dev-controller `prepare()` 슬림화 — sass 만 유지. cssPlugin 이 PostCSS/css-modules 단독 처리 | Vite parity 완전 / 책임 일원화 | cssPlugin 비대화, sass↔dev-controller state 통신 필요 |
| **B** | dev-controller 가 sequencing 안에서 cssPlugin 의 onLoad 직접 호출 (plugin 추상화 위반) | invariant 유지 / cssPlugin build 동작 무변경 | 결합도 폭증 |
| **C** | 2-pass + marker dedup — dev-controller 가 처리한 파일에 marker, cssPlugin onLoad 가 marker 보면 skip | 최소 변경 | fragile, PR-3b 의 dev path 가 사실상 dead |

v2 의 axis 1/2 결정 후 재평가. axis 1 = D1a + axis 2 = D2b 채택 시 옵션 A 가 자연스러움.

### Axis 4 — 사용자 explicit `css({...})` dedup

이슈 #3836 의 dedup 동작. PR-3a 사라지면 `resolveAppPlugins` helper 자체 없음 → 새 RFC 의 plugin auto-prepend 메커니즘 일부로 흡수. v2-E 가 새 helper 도입 + dedup.

## 4. 권장 sub-PR 분해 (v2)

각 sub-PR 의 게이트 = `/code-review max` 통과 + **정확한 통합테스트 list** + measure-first.

| # | scope | 통합테스트 gating list |
|---|---|---|
| **v2-A** | D1a — `runAppBuild` 가 async `build` 호출로 전환. `buildAppSync` 는 thin sync wrapper 로 유지 (export 보존). dispatch 분기 (`runAppBuild`/dev mode 진입점) 변경 | `tests/integration/app-builder/build-basics`, `styles/postcss`, `styles/sass`, `styles/css-modules-basic` (회귀 0 필수) |
| **v2-B** | 새 cssPlugin 재설계 — D2b (절대경로 emit) 로 module CSS 처리. PostCSS 도 async 호출. unit test full coverage. caller (`runAppBuild`/`runAppDev`) 가 root/mode 명시 의무화 (#3835 흡수) | `css.test.ts` 신규 module branch unit + 기존 `styles/css-modules-basic`/`-postcss` 회귀 가드 |
| **v2-C** | dev-controller `prepare()` slim down (axis 3 옵션 A, sass 만 유지) + cssPlugin 으로 PostCSS/css-modules 위임. sass→postcss→css-modules invariant 통합테스트 유지 | `Sass output flows through PostCSS before CSS Modules scoping` (dev-controller.ts:351-357 가드), `styles/dev`, `styles/sass`, `styles/css-modules-postcss` |
| **v2-D** | runAppDev wiring + 이슈 #3834 (runBundle cssPlugin forward). watch+HMR rebuild 의 cssPlugin chain 일관성 | `dev-hmr/comprehensive-e2e`, `dev-server/restart`, `styles/dev` |
| **v2-E** | 새 dedup helper 도입 (이슈 #3836). user explicit `css({...})` 시 default skip. `resolveAppPlugins` 또는 다른 이름 — RFC v1 의 `app-default-plugins` 와 의미 동일하나 sync/async dispatcher 안전 | `app-default-plugins.test.ts` 신규 (dedup edge case 6+) |

## 5. 미해결 finding 의 별도 트래킹 (v2 갱신)

PR-3b verify 의 finding (#1 / #3 / #4) 와 A-1 attempt 의 finding (a1-#1 ~ a1-#5) 의 v2 재평가:

| finding | v2 처리 | acceptance criterion |
|---|---|---|
| #1 runBundle cssPlugin forward (이슈 #3834) | **v2-D 단계 (dev wiring)** — D1a'' (pre-warm) 채택 후 cssPlugin 가 caller-side 에서 main thread async 실행 → result 가 sync buildAppSync 의 native 호출 전에 commit | v2-D 머지 시 dev mode 의 cold-start + graphChanged + sass-rebuild 가 모두 동일 cssPlugin chain 사용 (e2e test 추가) |
| #3 NODE_ENV vs configEnv.mode (이슈 #3835) | **v2-B 의 hard-bind acceptance** — caller (`runAppBuild`/`runAppDev`) 가 `css({ root, mode })` 명시 전달 의무. v2-B descope 시 별도 standalone hot-fix 트랙으로 분리 | v2-B PR test 가 caller 가 `root`+`mode` 명시한 case + 미명시 시 default fallback (warn) 검증. v2-B 가 미머지면 #3835 가 standalone hot-fix 로 진행 |
| #4 dedup (이슈 #3836, hot-fix #3837 close) | **v2-E 단계** | v2-E PR test 가 user explicit `css()` 시 default skip + name 정확 일치 |
| a1-#1 proxy namespace mismatch | **axis 2 (D2b 채택, source-tree 절대경로 emit)** 로 자동 해소 | v2-B 의 PR test 가 다른 dir 의 module CSS 2개 + proxy resolve 검증 |
| a1-#2 prototype shadowing | css-modules.ts:236-241 사전 존재 — RFC 와 **무관 별도 hot-fix** (`Object.create(null)` 또는 `Object.hasOwn` 가드). RFC 머지 wait 없이 즉시 가능 | standalone PR — `Object.hasOwn` 가드 + `.constructor` class test |
| a1-#3 basename collision | **axis 2 (D2b)** 로 자동 해소 (각 dir 별 다른 source-tree 절대경로) | v2-B PR test |
| a1-#5 cwd-leaked hash | **v2-B caller 가 root 명시로 흡수** | v2-B test 가 `process.cwd()` 변경에 대해 결정성 검증 |

## 6. 결정 가이드 (v3) — 머지 전 합의 항목

본 RFC PR (#3833) 머지 전 다음 결정:

1. **axis 1**: **D1a''** (caller-side pre-warm, v3 권장) 채택 여부 — v2-A 의 D1a 구현 회귀 (§1.6) 후 폐기. D1a'' 가 Vite/esbuild reference 정합 + sync × async 충돌 회피
2. **axis 2**: **D2b (절대경로 emit) 권장** — D2a (virtual id) 는 plugin namespace infra 별도 epic 의존, future work
3. **axis 3**: 옵션 A (dev-controller slim down) — axis 1+2 결정 후 자연스러움. v2-C 에서 진행
4. v2-A ~ v2-E sub-PR 순서 + 각 게이트 (위 §4 표) 동의 여부 — **v2-A 재정의 필요** (D1a → D1a'' 전환에 따른 작업 범위 갱신)
5. **a1-#2 (prototype shadowing)** standalone hot-fix 분리 여부 — RFC 무관, 즉시 가능

---

**Refs**:
- PR-3a fb2b04af (revert PR #3838)
- PR-3b (보류, push 안 됨)
- A-1 attempt (보류, branch 폐기)
- #3837 hot-fix dedup (close — PR-3a revert 와 함께)
- Vite `resolvePlugins` (dist/node/chunks/dep-*)
- esbuild plugin namespace (`onResolve({ filter, namespace })`) — ZTS 미지원
- ZNTC dev-controller `prepareAppCssPipelineRoot` 351-357 (sass→postcss→css-modules invariant)
- ZNTC plugin types: `packages/core/index.ts` onResolve/onLoad = `{filter: RegExp}` only (namespace 부재)

---

## 7. 2026-05-27 v2-B 재검증 — stale 도장 (재시도 차단)

본 RFC 의 v2-B (cssPlugin D2b 절대경로 재설계 + #3835 caller root/mode hard-bind) 가 D1a'' Phase 1+2 + revert + follow-up 머지 누적으로 **통째로 해소됐음을 코드·런타임 재현으로 확정**. v2-B 가 의도한 모든 finding 이 main HEAD `51eee6e2` 에서 더 이상 재현되지 않는다. 재타진 차단.

### 7.1 axis 2 (D2b) — a1-#1 / a1-#3 main 자연 해소 (unit-test 재현 검증)

`packages/web/src/style/css-modules.ts` 의 `transformCssModules` 를 직접 호출해 다른 dir / 같은 basename 시나리오 재현:

```
root/
├── a/btn.module.css   { .root { color: red; }, .label }
└── b/btn.module.css   { .root { color: blue; }, .danger }
```

main HEAD 결과:

| 검증 항목 | 결과 |
|---|---|
| fs collision (다른 dir 같은 basename) | ✅ 없음 — `/<root>/a/btn.module.zntc.css` vs `/<root>/b/btn.module.zntc.css` **별개 절대경로 위치 emit** |
| scoped class hash 동일성 | ✅ 다름 — `a/btn .root → btn_root__DzQ0UI7Q` vs `b/btn .root → btn_root__ZzcMXT8A` (`rel`+local 기반 sha) |
| proxy cssImport `./basename` resolve | ✅ 각 proxy 가 자기 dir 의 `.module.zntc.css` 정확히 가리킴 (relative resolve 자연 동작) |
| **a1-#1 proxy namespace mismatch** | **재현 안 됨** |
| **a1-#3 basename collision** | **재현 안 됨** |

a1-#1/a1-#3 는 A-1 attempt (이미 closed) 시점 회귀였고, A-1 폐기 + PR-3a revert (#3838) + D1a'' (#3844/#3845/#3849/#3856/#3859) 머지 후 main 에는 **자연스러운 fs constraint** (`writeFileSync` 가 source-tree 절대경로, proxy 가 같은 dir relative import) 로 자동 해소.

### 7.2 #3835 — caller root/mode divergence: CLOSE as not-planned

D1a'' Phase 1/2 머지 후 `@zntc/web/css` 의 `css()` factory 의 `onLoad` 가 **사실상 dead code**. caller-pre-warm path 가 항상 `postcssOverride` 를 `prepareAppCssPipelineRoot` 에 전달 → `process.env.NODE_ENV` / `process.cwd()` 분기 미실행. CLI / vitePlugin / NAPI 사용자 모두 caller-pre-warm path 거침 → 영향 0. 사용자가 issue #3835 를 **CLOSE as not-planned** 로 종결.

`packages/web/src/css/index.ts:89-95` 의 fallback 코드 (`options.root ?? process.cwd()`, `options.mode ?? (process.env.NODE_ENV === 'production' ? 'production' : 'development')`) 는 잔존하지만 도달 불가 path. 미래 onLoad path 재활성화 (예: D1a 재시도 or 직접 NAPI 호출 사용자) 시 별도 issue 트랙.

### 7.3 v2-B 자체 stale — 전면 NO-GO

v2-B 의 의도 vs 실제 main 상태:

| v2-B 의도 | 실제 main | 결정 |
|---|---|---|
| D2b 절대경로 emit (a1-#1/a1-#3 해결) | §7.1 unit-test 재현 자연 해소 | **NO-GO** (이미 해결) |
| PostCSS async 호출 (sync × async 회피) | D1a'' caller-pre-warm 으로 해소 (#3844/#3845) | **NO-GO** (이미 해결) |
| caller root/mode hard-bind (#3835) | issue CLOSE as not-planned (onLoad dead) | **NO-GO** (이미 해결) |

→ **v2-B 전체가 D1a''+revert+follow-up 머지 누적으로 통째로 해소됨**. RFC §4 의 v2-B sub-PR 분해는 **착수 불필요** = 빈 작업. 본 RFC §1 ~ §6 의 v2-B 언급은 역사적 기록으로 유지하되 §7 도장이 운영 규칙.

### 7.4 잔존 (v2-B 와 무관, 별도 트랙)

- **a1-#2 (prototype shadowing)** — `css-modules.ts:236-241` 의 `Object.create(null)` 가드 이미 적용 (#3840 머지). RFC §6.5 와 별개로 처리 완료.
- **axis 3 (dev-controller slim down)** — axis 2 가 stale 라 reframing 필요. D1a'' 머지 이후 dev-controller `prepare()` 의 책임이 사실상 axis 3 옵션 A 와 거의 같은 형태로 수렴. 별도 RFC 또는 RFC follow-up 으로 진행.
- **axis 4 (#3836 dedup)** — `dropCallerPreWarmedCssPlugin` helper (#3849) 로 흡수.

### 7.5 운영 규칙

- v2-B sub-PR (D2b 절대경로 / cssPlugin 재설계 / #3835 hard-bind) 재타진 시 본 §7 + `project_2538_4_4_in_progress` 메모리로 즉시 종결
- 새 CSS pipeline finding 발견 시 먼저 `transformCssModules` 직접 호출 unit-test 재현 → main 에서 안 재현되면 A-1 시점 회귀였는지 확인
- axis 3 reframing 은 §10 도장 참조 (v2-B 와 같은 stale 패턴)

## 10. 2026-05-27 axis 3 stale 도장 (옵션 A/B/C 폐기, dev-controller 의도 설계 확정)

audit 결과 RFC §3 axis 3 옵션 A (dev-controller `prepare()` slim down + cssPlugin 부활) 가 **main 의 자연 수렴 방향과 정반대**임을 코드로 확정. 옵션 A/B/C 모두 폐기, dev-controller 의 현재 형태를 의도된 설계로 도장.

### 10.1 자연 수렴 결과 정량 (audit)

| 항목 | RFC §3 axis 3 옵션 A 의도 | 실제 main 자연 수렴 |
|---|---|---|
| `prepareAppCssPipelineRoot` (`dev-controller.ts:305-480`) | sass-only 슬림화 | **sass + PostCSS + css-modules 세 단계 모두 담당 (175 LOC)** |
| `@zntc/web/css` cssPlugin (`packages/web/src/css/index.ts:70-142`) | PostCSS/css-modules 단독 처리 | **dead code** (`dropCallerPreWarmedCssPlugin` 가 dispatcher 에서 항상 제거, onLoad 미도달) |
| `runPostcssForAppDev` (`packages/web/src/style/postcss.ts:288-466`) | cssPlugin onLoad async 호출 | dev-controller 의 `afterBundle` 에서 직접 호출 (`changedPath` 기반 incremental) |
| sass→postcss→css-modules invariant | cssPlugin 안에서 보장 | dev-controller `prepareAppCssPipelineRoot` §RFC §2 가드 (L405-410) 로 보장 |

자연 수렴 방향 = **dev-controller 책임 통합 + cssPlugin dead**. RFC §3 axis 3 옵션 A 의 정반대.

### 10.2 옵션 A 가 불가능한 이유

- **cssPlugin onLoad 는 async** — `prepareAppCssPipelineRoot` 가 호출되는 dev/build path 는 sync dispatcher (`buildAppSync`) → cssPlugin onLoad 진입 시 `syncPluginPromiseFailure` 변환 → `BundleFailed` (§1.6 의 v2-A 회귀 와 같은 root cause)
- **D1a'' caller-pre-warm 이 그 충돌을 회피** — caller (`runAppBuild`/`runAppDev`) 가 `extractCssPostcssOverride` 로 옵션 추출 후 prepare 의 PostCSS 단계로 forward. cssPlugin 자체는 sentinel-holder 만
- axis 3 옵션 A 가 의도한 "cssPlugin 활성화 + dev-controller slim" 은 sync dispatcher × async onLoad 충돌 → **선행 조건 미충족**

### 10.3 axis 3 옵션 A/B/C 폐기 + dev-controller 현재 형태 의도 설계 도장

| 옵션 | 폐기 사유 |
|---|---|
| **A (dev-controller slim + cssPlugin 부활)** | §10.2 cssPlugin onLoad async × sync dispatcher 충돌 (D1a'' 머지로 영구 해소된 영역의 역방향) |
| **B (dev-controller 가 cssPlugin onLoad 직접 호출)** | RFC §3 명시 "plugin 추상화 위반 / 결합도 폭증". 게다가 §10.2 의 async/sync 충돌은 동일 |
| **C (2-pass + marker dedup)** | RFC §3 명시 "PR-3b 의 dev path 가 사실상 dead". A-1 attempt 의 a1-#1/a1-#3 finding (RFC §7.1 자연 해소) 으로 무의미 |

→ **dev-controller 의 현재 형태 (sass + PostCSS + css-modules 통합 + cssPlugin sentinel-holder) 가 의도된 설계**. axis 3 옵션 A 가 RFC #3833 v3 §3 에 "axis 1=D1a + axis 2=D2b 채택 시 옵션 A 가 자연스러움" 으로 적힌 것은 axis 2 가 stale (RFC §7.3 자연 해소) 이전의 가정 — axis 2 stale 후 옵션 A 도 함께 stale.

### 10.4 잔여 정리 영역 (선택적, ROI 작음)

audit 정량 결과 ~100 LOC 의 cosmetic refactoring 가능성만 잔존:

| 영역 | LOC | 효과 |
|---|---|---|
| F1 `runPostcssForAppDev` → dev-controller inline | ~20 | 코드 응집성 향상 (refactor, 동작 무변경) |
| F2 dev-controller.ts 파이프라인 주석 강화 | ~30 | RFC §2 가드 의도 명시 (docs) |
| F3 cssPlugin `onLoad` dead code 정식 제거 또는 sentinel-only 명시 | ~50 | future "async pre-warm path" 예비용 명시 또는 정리 |

위 F1/F2/F3 는 **axis 3 reframing 의 의무사항 아님**. 옵션이지 필수 아닌 정리. 별도 small refactor PR 또는 영구 보류.

### 10.5 운영 규칙

- axis 3 reframing 재질문 시 본 §10 + `project_2538_4_4_in_progress` 메모리로 즉시 종결
- "dev-controller slim down" / "cssPlugin 부활" / "sync dispatcher 에 async hook" 류 가설 재시도 절대 금지
- F1/F2/F3 cosmetic refactor 는 사용자 명시 요청 시만 진행 — 자동 분류 없음
- dev-controller 의 sass + PostCSS + css-modules 통합은 D1a'' caller-pre-warm 아키텍처의 자연 도달점이며 의도된 설계

## 11. 2026-09-21 측정 — 사전 패스의 비용과 D2a 선행 조건 재판정 (제안)

§7 / §10 의 stale 도장은 **axis 1(sync/async) · axis 2(D2b) · axis 3(dev-controller 책임)** 에
대한 것이고, 그 결론은 유효하다. 본 절은 그 세 축이 **프레이밍한 적 없는 네 번째 축** —
**소스 재작성이 강제하는 전체 트리 복사의 비용** — 을 측정해 기록한다.

⚠️ 본 절은 §10.5 가 금지한 세 가설("dev-controller slim down" / "cssPlugin 부활" /
"sync dispatcher 에 async hook") 중 **어느 것도 되살리지 않는다.** 셋 다 sync dispatcher
위에서 무언가를 하려는 시도였고, 아래 제안은 그 전제 자체를 먼저 바꾸는 순서를 따른다.

### 11.1 측정된 비용 — cold 는 트리 크기에 비례, warm 은 무관

동일 트리에 **CSS Module 을 한 개만** 두고 `zntc build` 를 잰 값이다.

| 트리 (import 되지 않는 JS 파일) | CSS 0개 (파이프라인 미진입) | CSS 1개 (파이프라인 진입) |
| --- | --- | --- |
| 0개 | 66ms | — |
| 5000개 | **76ms** | **798ms / 810ms** |

CSS **한 개** 때문에 같은 트리가 **10.5배** 느려진다. CSS 120개일 때가 886ms 였으므로
그중 CSS 처리는 ~90ms 뿐이고 **나머지 ~720ms 는 앱 루트 통째 복사·스캔**이다.
병목은 CSS 양이 아니라 **트리 크기**다.

warm 은 영향받지 않는다. `reuseRoot` + `syncDirty` 가 복사를 건너뛴다.

| 트리 | warm CSS 편집 (median of 5) | temp root 재사용 |
| --- | --- | --- |
| JS 0개 | 54ms | 예 |
| JS 2000개 | 48ms | 예 |
| JS 5000개 | 49ms | 예 |

⚠️ 기동 직후 **첫 CSS 편집만** 2000/5000 트리에서 20s 타임아웃이 한 번씩 났다(이후 편집은
전부 ~50ms). 첫 dirty 에서 full prepare 가 한 번 더 도는 것으로 보이나 **미확인**.

### 11.2 비용의 원인은 sync/async 가 아니라 **소스 재작성**

D1a''(#3844/#3845) 머지로 async 훅은 caller-pre-warm 으로 이미 돌고 있다. 그런데도 복사는
남아 있다. 원인은 `rewriteCssModuleReferences` (`css-modules.ts:190`) 가 **사용자 소스의
import 문자열을 고쳐 쓰고**, 번들러가 **그 고쳐진 트리**(`prepareRoot = pipelineRoot ?? root`)
를 읽기 때문이다. 재작성을 하는 한:

> 2026-12-25: 소스 재작성은 없앴다. 이제 번들러가 경로를 해석할 때 옆에 있는 처리 결과를 고른다. 복사본은
> Sass·PostCSS 결과를 둘 곳으로 남아 있다.

1. 사용자 트리를 건드릴 수 없으므로 **temp root 전체 복사**가 필요하고
2. import 될 수 있는 **모든 파일**이 거기 있어야 하므로 복사 범위를 좁힐 수 없다

즉 이 비용은 **재작성 방식과 분리 불가**다. axis 1 이 해결돼도 남는다.

### 11.3 D2a 선행 조건 재판정 — 측정 결과 **이미 충족**

§6.2 는 D2a(on-demand 로더)를 *"plugin namespace infra 별도 epic 의존, future work"* 로
닫았다. 그 판정의 근거는 `onResolve/onLoad` 가 filter-only 이고 namespace 필드가 없다는
것이었다. 그런데 **namespace 필드는 esbuild 방식이고, rollup/vite/rolldown 은 필드 없이
가상 id 규약으로 같은 일을 한다.** 실측:

| 검증 항목 | 결과 |
| --- | --- |
| esbuild `{ path, namespace }` | 동작 (레퍼런스 확인) |
| rolldown 가상 id(`\0` 접두사) | 동작 (레퍼런스 확인) |
| **zntc `onResolve` 가 임의 경로 반환 → `onLoad` filter 매칭** | **동작** (errors 0, 디스크에 없는 경로 통과) |
| **`onLoad({filter:/\.module\.css$/})` 가 `loader:'js'` 로 JS 반환** | **동작** — 재작성/프록시 없이 번들에 인라인 |
| **`.scss` 를 `onLoad` 에서 컴파일 → `loader:'css'`** | **동작** — `main.css` 에 정상 방출 |
| **`this.emitFile` 로 scoped CSS 방출** | **동작** — `outputFiles: ["bundle.js","scoped/a.module.css"]` |
| **emit 된 asset 이 앱 `<link>` 주입기에 잡힘** | **동작** — `<link rel="stylesheet" href="/styles.css" data-zntc-css>` |
| **watch 에서 훅 재실행 + 내용 갱신** | **동작** — `SCOPED_navy` → CSS 편집 → `SCOPED_teal` |
| **순서 불변식(sass→postcss→css-modules)** | **한 훅 안에서 보장됨** — PostCSS 가 주입한 `.injected` 가 `.injected__s` 로 scoped |
| on-demand 로더의 cold (5000 JS 트리, CSS 1개) | **7~8ms** (앱 파이프라인 798ms) |

순서 불변식 결과가 특히 중요하다. §2 는 *"cssPlugin filter 가 module CSS 를 건너뛰므로
Tailwind `@apply` 가 module CSS 안에서 죽는다"* 를 근거로 들었는데, 그건 **처리를 훅별로
쪼갰을 때**의 문제다. `.module.scss` 하나에 대해 **한 훅이 세 단계를 순서대로** 수행하면
불변식이 자연히 유지된다 (Vite `vite:css` 와 동일).

### 11.4 남은 단 하나의 블로커 — 앱 빌드의 sync 경로

위 프로브는 전부 `build()` / `watch()`(async) 에서 돌았다. 앱 빌드는 `buildAppSync`
(`zntc.mjs:855`) 를 쓰고 그 경로는:

- async 훅 → 즉시 실패 (실측: `Plugin "…" failed in load: buildSync() does not support async plugin hooks`)
- `this.emitFile` **미지원** (`plugin_bridge.zig` 주석 — "async build() 만 PR3/5 지원")

그리고 **async 를 금지하는 길은 막혀 있다** — Tailwind v4 는 동기 실행 불가 (실측:
`Error: Use process(css).then(cb) to work with async plugins`). 즉 D1c 는 여전히 무효.

### 11.5 제안 — 1단계만 먼저

| 단계 | 내용 | 위험 |
| --- | --- | --- |
| **1** | **옵션 빌더 단일화** — `prepareAppNapiOptions` 공통 helper 추출. §1.6 이 v2-A 회귀의 원인 가설로 "옵션 파싱 mirror drift" 를 지목하고 해법 이름까지 적어 둔 그것 | **낮음. 단독 머지 가능하고 그 자체로 가치 있음** |
| 2 | 앱 빌드를 `build()`(async) 로 전환 | **높음 — PR#3839 가 여기서 회귀로 닫혔다.** 1단계 없이 재시도 금지 |
| 3 | CSS Modules/sass 를 `onLoad` 로 (§11.3 토대) | 2단계 선행 |
| 4 | 재작성 + temp root 복사 제거 → §11.1 비용 소멸 | 3단계 선행 |

**1단계만 제안한다.** 2~4 는 본 절의 측정을 근거로 별도 합의가 필요하다.

### 11.6 미측정 (착수 전 확인 필요)

- 위 cold 수치의 훅은 **단순 프로브**다. 실제 PostCSS config 탐색 / Tailwind 스캔 비용 미포함
- dev 의 HMR 세부(css-update href 정합, 증분 캐시)가 로더 모델에서 어떻게 되는지
- §11.1 의 "첫 CSS 편집만 느림" 현상의 원인

### 11.7 관련 이슈

- **#4678** (미제외 dev outdir 에서 CSS Module 중복 처리, +38%) — §11.1 비용의 한 증상.
  구조 수정 전까지는 완화(마커 또는 `.zntc-dev` 깊이 무관 스킵)만 가능
