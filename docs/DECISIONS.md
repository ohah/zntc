# ZNTC Decision Records

프로젝트 진행 중 내려야 할 의사결정 목록과 당시 상태.

> 이 문서는 historical decision log 이다. 최신 구현/노출 상태는 `docs/ROADMAP.md`,
> `documents/src/content/docs/reference/cli.md`, `docs/CONFIG.md` 를 기준으로 확인한다.

---

## 결정 완료

### D001: 프로그래밍 언어
- **결정**: Zig
- **이유**: 학습 목적 + arena allocator가 언어 네이티브, SIMD @Vector 빌트인, 빠른 컴파일, C ABI 호환, 작은 WASM 출력

### D002: 타입 체크
- **결정**: 안 함
- **이유**: SWC/oxc/Bun/esbuild 전부 동일 전략. tsc에 위임

### D003: Stage 3 Decorator
- **결정**: 후순위 (스펙 안정화 후)
- **이유**: oxc와 같은 전략. 스펙 불안정 + 유지보수 부담

### D004: AST 메모리 설계
- **결정**: 인덱스 기반 + arena allocator
- **이유**: 안정성 (use-after-free 방지) + 성능 (캐시 효율)

### D005: TypeScript 버전 지원 범위
- **결정**: TS 5.8 (최신 stable) 전체 지원, 새 버전 나오면 점진적 추가
- **이유**: TS 구문은 누적(상위 호환). 5.8 파서를 만들면 4.x도 자동 파싱. 버전별 차이는 트랜스포머 분기로 처리

### D006: ESM / CJS 출력 형식
- **결정**: ESM + CJS 둘 다 지원. UMD는 Phase 6 (번들러)에서 추가
- **이유**: SWC/oxc 둘 다 지원. UMD는 사용 빈도가 낮아 후순위

### D007: ES 다운레벨링 타겟 범위
- **결정**: 처음엔 안 함 (TS 변환만). Phase 6에서 ES2024→ES2016 순으로 점진적 하향 추가. ES2015는 그 이후. ES5는 미정
- **이유**: oxc와 같은 전략. 최신 변환이 단순하므로 위에서 아래로 내려감. ES2015 변환(클래스, 구조분해 등)은 난이도가 급상승하므로 후순위
- **참고**: oxc는 ES2016 이상 완성, ES2015는 화살표 함수만 지원. SWC는 ES5까지 전부 지원

### D008: JSX Transform 방식
- **결정**: Classic + Automatic 둘 다 지원
- **이유**: 파서에는 영향 없음. JSX 구문 파싱은 동일하고 트랜스포머에서 설정으로 분기. SWC/oxc 둘 다 전부 지원

### D009: 소스맵
- **결정**: 3가지 모드 전부 지원. **현행화 (2026-06-15)**: 코드의 `SourceMapMode` enum 은 `linked` / `external` / `inline` 이다 (원안 명칭 `external`/`hidden` 에서 이름이 정리되며 의미가 재배치됨 — `fromString` 은 `"linked"`/`"external"`/`"inline"` 만 받음).
- **이유**: 소스맵 코어를 한 번 만들면 출력 방식은 플래그 차이일 뿐. 프로덕션 도구라면 전부 필요
  - `inline`: JS 파일 끝에 base64 data URL 로 삽입 (개발용)
  - `linked` (기본): 별도 .map 파일 생성 + JS 에 `//# sourceMappingURL` 주석 (프로덕션 표준). 두 파일이 나란히 놓이므로 주석과 맵의 `file` 에는 디렉터리 없이 파일명만 적는다
  - `external`: .map 생성하지만 JS에 URL 주석 안 넣음 (Sentry/CI 등 별도 업로드용 — 원안의 `hidden` 에 해당)

### D010: tsconfig.json 지원 범위
- **결정**: 모든 옵션을 파싱하되, Phase별로 사용 범위를 구분
- **이유**: 추후 번들러 확장 시 tsconfig 파서를 다시 만들지 않도록 미리 전부 파싱

| 옵션 | 트랜스파일러 (Phase 3-5) | 번들러 (Phase 6) |
|------|------------------------|-----------------|
| target | O | O |
| module | O | O |
| jsx / jsxFactory / jsxFragmentFactory / jsxImportSource | O | O |
| experimentalDecorators / emitDecoratorMetadata | O | O |
| useDefineForClassFields | O | O |
| verbatimModuleSyntax | O | O |
| alwaysStrict | O (CJS 출력 시 "use strict" 삽입) | O |
| extends | O (tsconfig 상속) | O |
| isolatedModules | 읽되 false면 경고 출력 (항상 true 동작) | 번들러에서 false 지원 가능 |
| paths / baseUrl | 파싱만, 사용 안 함 | **활성화** |
| moduleResolution | 파싱만, 사용 안 함 | **활성화** |
| strict (하위 옵션들) | 무시 (타입 체크 전용, 출력 JS에 영향 없음) | 무시 |

### D011: isolatedModules 모드
- **결정**: 항상 isolatedModules 모드 (파일 단위 독립 처리)
- **이유**: SWC/oxc/esbuild/Bun 전부 이 방식. 크로스 파일 분석은 번들러 영역. const enum은 같은 파일 내에서만 인라이닝, 크로스 파일은 일반 enum으로 폴백

### D012: 에러 출력 형식
- **결정**: 코드 프레임(기본) + JSON (`--format json`)
- **이유**: CLI 도구의 첫인상이 에러 메시지에서 결정됨. 코드 프레임은 사람이 읽기 좋고, JSON은 에디터/CI 연동용. 렉서부터 line/column 추적 필수

### D013: Plugin / 확장 시스템
- **결정**: WASM 플러그인 (Phase 6)
- **이유**: 초기에는 코어에 집중. WASM 플러그인은 언어 무관 + 샌드박싱 가능. SWC도 WASM 플러그인 방식

### D014: 공개 AST API 제공 여부
- **결정**: WASM으로 공개 (Phase 6)
- **이유**: 브라우저 플레이그라운드, JS에서 AST 직접 조작 가능. Bun이 안 하는 것을 해서 차별화. linter/formatter/codemod가 zntc 위에 올라올 수 있는 생태계 기반

### D015: 소스 위치 저장 방식
- **결정**: start + end byte offset (8바이트, oxc 방식). line/column은 별도 line offset 테이블에서 lazy 계산
- **이유**: 코드 프레임 에러 출력(D012)에서 밑줄(`^^^^`) 표시에 end가 필요. esbuild/Bun은 start만(4바이트)이지만 에러 범위 표시가 제한적. oxc/SWC도 start+end 방식
- **참고**: line/column은 AST 노드에 저장하지 않음 (4개 도구 모두 동일). 에러 출력이나 소스맵 생성 시 line offset 테이블에서 계산

### D016: 헬퍼 함수 전략
- **결정(원안)**: 인라인 + 외부(tslib) 둘 다 지원
- **현행화 (2026-06-15)**: 현재 코드는 **인라인 경로만** 구현되어 있다. `externalHelpers`/`importHelpers` 류의 옵션이 CLI/NAPI/config 어디에도 없으며, tslib 는 인라인 헬퍼의 이름 충돌 가드(`runtime_helper_names.zig` TSLIB_UMD_EXPORTS) 용도로만 등장한다. 외부(tslib import) emit 모드는 미구현 — 향후 수요 시 재논의.
  - 기본: 인라인 (파일마다 필요한 헬퍼를 삽입). 또한 일부 헬퍼는 가상 모듈로 자동 주입(`runtime_helper_modules.zig`)
  - (미구현) 외부: `import { __awaiter } from "tslib"`

### D017: .d.ts 생성 (isolatedDeclarations)
- **결정**: 지원 (Phase 5)
- **이유**: TS 5.5의 isolatedDeclarations로 타입 체크 없이 .d.ts 생성 가능. oxc만 지원하고 SWC/esbuild는 미지원 → 큰 차별화 포인트. 파서가 타입 어노테이션을 AST에 보존해야 하므로 파서 설계에 영향

### D018: loose 모드
- **결정**: Phase 6에서 추가
- **이유**: 스펙 준수가 우선. loose 모드는 비표준이지만 빠른 출력이 필요한 프로젝트를 위해 추후 제공. Babel/SWC는 지원, esbuild는 미지원

### D019: 렉서 추가 기능
- **결정**: 아래 항목 전부 지원
  - **Hashbang (`#!`)**: 첫 줄의 `#!/usr/bin/env node`를 주석으로 인식 + 출력에 보존
  - **BOM 처리**: UTF-8 BOM(0xEF 0xBB 0xBF)을 파일 시작에서 스킵, 출력에는 넣지 않음
  - **줄 끝 문자**: `\n`, `\r\n`, `\r`, U+2028, U+2029 전부 줄바꿈으로 인식
  - **유니코드 식별자**: `\uXXXX`, `\u{XXXX}` 이스케이프 시퀀스 지원 + 정규화
  - **import attributes** (구현은 렉서가 아니라 **파서** — `parseImportAttributes`. `with`/`assert` 는 렉서가 일반 식별자로 토큰화하고 파서가 contextual 로 판별): ES2024 `with { type: "json" }` + deprecated `assert { ... }` 둘 다 파싱. 네 경로 모두 AST 보존 + codegen 라운드트립:
    - static `import x from "./y" with { ... }` · dynamic `import("./y", { with: {...} })` · `export { x } from "./y" with { ... }` · `export * / export * as ns from "./y" with { ... }`
    - `assert` 는 static 에서 `with` 로 자동 마이그레이션 (ES2024 표준 통일)
  - **direct eval 감지**: `eval()` 직접 호출 감지 → 해당 스코프 변수 최적화 비활성화

### D020: define (전역 치환)
- **결정**: 지원 (Phase 3)
- **이유**: `process.env.NODE_ENV` → `"production"` 등 거의 모든 프로젝트에서 필요. esbuild의 킬러 피처

### D021: import.meta CJS 변환
- **결정**: 지원 (Phase 3)
- **이유**: ESM→CJS 변환 시 `import.meta.url` → `require('url').pathToFileURL(__filename).href` 등 변환 필요. esbuild 방식 참고
- **`--platform=node`가 아닐 때**: ES 모듈이 아닌 출력은 시작할 때 자기 주소를 변수에 담고 `import.meta.url`은 그 변수를 읽는다. 주소는 스크립트(`document.currentScript`) → 페이지 → worker 순서로 찾고, CommonJS와 UMD는 Node에서도 불러올 수 있으므로 마지막으로 `__filename`을 쓴다. `require('url')`은 쓰지 않는다. 이 출력을 브라우저용으로 다시 묶는 번들러가 찾지 못해 빌드가 실패한다. 주소를 읽지 않는 파일에는 넣지 않는다. React Native에는 주소가 없어 빈 문자열이다.

### D022: Legal 코멘트 처리
- **결정**: 지원 (Phase 4)
- **이유**: `@license`, `@preserve` 주석 처리. esbuild의 `--legal-comments` 옵션 참고 (none/inline/eof/external)

### D023: --platform 옵션
- **결정**: browser / node / neutral 3가지 (Phase 5)
- **이유**: `import.meta`, `__dirname`, `require` 등의 변환 동작이 플랫폼에 따라 다름. esbuild와 동일

### D024: Flow 타입 시스템 지원
- **결정**: 지원 (Hermes C++ 파서를 Zig에서 C ABI로 링크)
- **이유**: React Native 프로젝트에서 Flow를 사용. 자체 구현 대신 Hermes 파서 임베딩으로 작업량 최소화
- **방식**: Hermes C++ 파서를 static library로 빌드 → Zig에서 @cImport로 호출 → ESTree AST 반환 → zntc가 변환/코드젠
- **참고**: hermes-parser(npm)는 이미 WASM 빌드 존재. SWC는 자체 Flow 스트리핑 구현, oxc는 미지원

### D025: `@__PURE__` / `@__NO_SIDE_EFFECTS__` 주석 추적
- **결정**: 렉서에서 지원
- **이유**: 트리쉐이킹의 핵심. esbuild/Bun/oxc 전부 렉서에서 이 주석을 토큰에 달아줌. 함수 호출이 부작용 없음을 표시하는 사실상 표준

### D026: JSX pragma 주석 감지 — 구현 완료
- **결정**: 지원 (lexer 감지 + transform 단계 module override)
- **이유**: `/** @jsx h */` / `/** @jsxFrag Fragment */` / `/** @jsxRuntime automatic */` / `/** @jsxImportSource preact */` (single-line `// @jsx h` 포함) 파일 주석에서 JSX 설정 per-file override. esbuild/Bun/SWC/TS/Babel 전부 지원
- **구현**: lexer(`Scanner`) 가 주석 스캔 중 감지 → `Ast.jsx_pragma_*` 로 carry → `TransformOptions.withModuleJsxPragmas(ast)` 가 module 단위로 `jsx_runtime`/`jsx_factory`/`jsx_fragment`/`jsx_import_source` override. 우선순위 file pragma > tsconfig/CLI. `@jsx`/`@jsxFrag` 는 effective runtime 이 classic 일 때만 효과 (automatic 에선 무시 — esbuild 는 error 이나 TS 처럼 관대)

### D027: AMD / SystemJS 모듈 출력
- **결정(원안)**: 미지원
- **현행화 (2026-06-15)**: **AMD 는 이후 구현되어 출시됨** — `Format.amd`, `format_wrapper.zig` 가 `define([...], function(...) {...})` prologue/epilogue 생성, CLI `--format=amd` (`cli/usage.zig`/`cli/options.zig`) + NAPI 노출 + 테스트 보유. SystemJS 는 여전히 미지원.
- **이유(원안)**: 거의 사장된 형식. SWC만 지원하고 esbuild/oxc/Bun은 미지원

### D028: Compiler Assumptions (Babel 호환)
- **결정**: Phase 6에서 점진적 추가
- **이유**: pure_getters, set_public_class_fields 등 20개+ 가정. 다운레벨링할 때만 의미 있으므로 ES 다운레벨링과 함께 추가. oxc 6개, SWC 20개+ 지원

### D029: React Fast Refresh
- **결정**: Phase 5에서 지원
- **이유**: HMR 필수. $RefreshReg$, $RefreshSig$ 헬퍼 삽입. Bun/SWC/oxc 전부 지원. 개발 서버(Vite, Next.js, Metro) 연동에 필요

### D030: 미니파이 세분화
- **결정**: Phase 6, 3가지 개별 제어 (whitespace / syntax / identifiers)
- **이유**: esbuild/Bun 방식. 디버깅용 공백만 제거, 프로덕션용 전부 등 유스케이스별 조합 가능

### D031: `--ascii-only` (ASCII 전용 출력)
- **결정**: 완성된 출력에 한 번에 적용 (`src/codegen/output_text.zig`). 번들러가 덧붙이는 코드와 이름은 코드젠을 거치지 않는다
- **이유**: non-ASCII를 `\uXXXX`로 이스케이프. 레거시 환경/빌드 파이프라인 호환. esbuild/SWC 지원

### D032: `--drop` (코드 제거)
- **결정**: Phase 3에서 지원 (console, debugger, labels)
- **이유**: 프로덕션 빌드 필수. `--drop=console`, `--drop=debugger`, `--drop-labels=DEV`. esbuild 방식 참고

### D033: `--keep-names` (함수/클래스 이름 보존)
- **결정**: Phase 6 미니파이어와 함께
- **이유**: 미니파이 시 Function.name 보존. React DevTools, 에러 스택트레이스에 필요. Object.defineProperty로 원래 이름 복원
- **이 옵션이 없으면 이름을 약속하지 않는다** (2026-12-26): 어느 타겟에서나 `Function.name`은 출력에 적힌 이름을 따른다. 예를 들어 `export default function () {}`의 이름은 `es2015` 이상의 번들에서 `_default`다. ES5 출력은 헬퍼 없이 적을 수 있을 때(`{ "default": function () {} }["default"]`) 원래 이름을 주지만, 기대할 수 있는 동작은 아니다.

---

### D034: 토큰 enum 설계
- **결정(원안)**: oxc 방식 — 세분화 `#[repr(u8)]` 플랫 enum (~208개), TS 키워드를 개별 토큰으로
- **현행화 (2026-06-15)**: 현재 `Kind` enum 멤버는 **142개** (~208 은 초기 추정치이자 stale). 숫자 11가지 세분화·JSXText 전용 토큰은 유효하나, **TS contextual 키워드 30개(`type`/`namespace`/`declare`/`as`/`satisfies`/`readonly`/`keyof`/`number`/`string`/`boolean` 등)는 개별 토큰을 폐기하고 일반 식별자로 통합됐다.** 이제 파서가 `isContextual`/`eatContextual` 헬퍼로 문자열 비교해 판별한다 (즉 "파서에서 문자열 비교 불필요" 라는 원안과 반대로 동작). 이유: TS contextual 키워드는 문맥에 따라 식별자로도 쓰여 전용 토큰이 오히려 파서 분기를 늘림.
- **참고**: esbuild/Bun은 ~86-107개 (미니멀), SWC는 ~120개 (Token + TokenValue 분리)

### D035: 문자열 인코딩
- **결정(원안)**: UTF-8 기본, lazy UTF-16 변환 (Bun 방식)
- **현행화 (2026-06-15)**: 렉서는 **UTF-8 소스를 직접 순회**한다. 원안의 "lazy UTF-16 변환" 메커니즘은 현재 코드에 없다 — `tokenText` 는 raw UTF-8 슬라이스, line/column 은 byte 컬럼(`getLineColumn`), 소스맵도 byte 컬럼이다. 필요 시 도입할 수 있으나 현재는 UTF-16 변환 경로가 존재하지 않는다.
- **이유(원안)**: 실제 JS 코드의 95%+가 ASCII라 변환 거의 안 일어남. UTF-8이면 소스를 슬라이스로 참조 가능 (복사 없음)

### D036: 렉서-파서 연동 방식
- **결정**: 파서가 렉서 호출 (esbuild/Bun 방식) + 옵션으로 토큰 저장 (oxc 방식)
- **이유**: 메모리 효율 (토큰 배열 없음), regex/JSX 컨텍스트 피드백이 자연스러움. 나중에 AST API(D014)/linter에서 토큰 저장 모드를 옵션으로 추가

---

## 전략적 의사결정 완료 (D001-D036)

---

## Phase별 미래 결정 사항 (구현 시작 시 논의)

### Phase 2 (파서) — 결정 완료

### D037: AST 노드 설계
- **결정**: 고정 24바이트 + 인덱스 참조 (Bun 방식)
- **이유**: 연속 메모리 배치 → 캐시 효율 최고. 작은 데이터는 인라인, 큰 데이터는 포인터로 arena에. 인덱스 참조로 use-after-free 원천 차단. Bun이 Zig로 검증. 나중에 C(16B 사이드 테이블)로 전환하기 어렵지만, 이미 최적에 가까움
- **참고**: oxc는 가변 크기(40-96B), esbuild는 Go GC

### D038: 스코프/심볼 테이블
- **결정**: 별도 패스 (파서와 분리, oxc 방식)
- **이유**: 파서는 AST만 생성, semantic analysis가 스코프/심볼을 구축. 관심사 분리로 유지보수/확장성 우수. linter/formatter/type checker가 semantic 모듈을 독립 재사용 가능. 속도 차이 30-50%이지만 oxc가 이 방식으로 SWC보다 3배 빠름 — 전체 아키텍처가 성능을 결정
- **참고**: Bun/esbuild는 파싱 중 구축 (A 방식)

### D039: 에러 복구 전략
- **결정**: 계속 파싱 (다중 에러 수집)
- **이유**: SWC/oxc/Bun/esbuild 전부 이 방식. 에러를 만나면 동기화 토큰(; } EOF)까지 스킵하고 계속 파싱. 한 번 실행에 여러 에러를 보여줘서 사용자 경험 좋음

### D040: 파서 패스 수
- **결정**: 2패스 (parse → visit, Bun 방식)
- **이유**: 각 패스가 한 가지 일만 해서 유지보수 쉬움. 새 변환 추가 시 visit에만 추가하면 됨. 속도 차이 20-30%이지만 Bun이 2패스로도 esbuild보다 빠름. 나중에 성능이 필요하면 패스 합치기 가능 (반대 방향은 재작성)

### Phase 3 (트랜스포머) — 결정 완료

### D041: Transformer 전략
- **결정**: 새 AST 생성 + 별도 Codegen (oxc/SWC 방식)
- **이유**: Phase 6에서 .d.ts 생성, 미니파이어, 번들러가 변환된 AST를 재사용해야 함. 24B 고정 노드 + ArrayList 구조에서 in-place 변환(노드 수 증가)은 매우 어려움. arena allocator로 원본 AST를 변환 후 한 번에 해제하면 메모리 2배 문제 완화
- **비교**: esbuild는 변환+출력 합침(빠르지만 확장 어려움), in-place 수정은 노드 증가 변환에 부적합
- **참고**: oxc(Visit+Traverse 분리), SWC(Fold+VisitMut) 모두 이 방식

### D042: Visitor 패턴
- **결정**: Switch 기반 + comptime 보조 (esbuild/Bun 방식)
- **이유**: 큰 switch문이 가장 단순하고 유지보수 쉬움. 새 변환 = case 추가. 점프 테이블 성능은 comptime 인라인과 실측 차이 미미 (노드당 3-5사이클, 초대형 파일에서 ~0.4ms). oxc를 이기는 핵심은 visitor 패턴이 아니라 메모리 레이아웃과 할당 최적화. comptime은 타입 삭제 대상 그룹 판별 등 반복적인 부분에만 보조 사용
- **비교**: comptime visitor(A)는 ~190개 인라인 함수로 icache 압박 위험. enter/exit 콜백(C)은 Zig에서 함수 포인터 간접 호출 오버헤드 + 과설계
- **참고**: esbuild(순수 switch), Bun(switch+comptime), oxc(trait visitor 코드생성), SWC(trait Fold/VisitMut)

### D043: 변환 순서 및 패스 전략
- **결정**: 단일 패스, 변환 우선순위로 순서 제어
- **이유**: 대부분의 변환이 독립적 (타입 스트리핑, JSX, 모듈). 의존성이 있는 경우(decorator→class) switch 내에서 순서 제어. 멀티 패스는 AST를 여러 번 순회하므로 성능 손해
- **변환 우선순위**: (1) 타입 스트리핑 (2) TS expression (as/satisfies/!) (3) enum→IIFE (4) namespace→IIFE (5) parameter property (6) JSX (7) ESM→CJS (8) decorator

### Phase 4 (코드젠) — 결정 완료

### D044: 들여쓰기 방식
- **결정**: Tab 기본 + Space 옵션 (oxc 방식)
- **이유**: Tab이 바이트 효율적 (1바이트 vs 2-4바이트). IndentChar enum으로 Tab/Space 선택 + indent_width로 Space일 때 너비 설정. minify 모드에서는 들여쓰기 완전 제거
- **비교**: esbuild(2 spaces 고정), SWC(4 spaces 고정, 변경 어려움), oxc(Tab/Space enum + width)
- **참고**: oxc가 가장 유연하고, 추후 Prettier 연동 시 Space 2/4 전환이 자연스러움

### D045: 줄바꿈 처리
- **결정(원안)**: `\n` 정규화 + CRLF 옵션 (SWC 방식)
- **현행화 (2026-06-15)**: 출력은 항상 `\n`. `CodegenOptions.newline` 필드는 존재하지만 CLI/NAPI/config 어디서도 값을 할당하지 않아 CRLF 옵션은 **현재 미동작(미배선)**. 크로스 플랫폼 CRLF 출력이 필요해지면 옵션을 배선해야 한다.
- **이유(원안)**: 내부적으로 `\n`으로 통일하고, 출력 시 설정에 따라 `\n` 또는 `\r\n`으로 변환
- **비교**: esbuild(`\n` 정규화), oxc(원본 구조 유지), SWC(설정 가능)

### D046: 소스맵 V3 VLQ 인코딩
- **결정**: 자체 구현 (esbuild/SWC 방식, ~30줄)
- **이유**: VLQ는 표준 알고리즘(sign bit → 5bit chunks → continuation bit → base64). esbuild/oxc/SWC 모두 자체 구현. 외부 의존성 불필요. Zig로 포팅 간단
- **구현 세부**: sign bit은 bit 0, 값은 5bit씩 분할, continuation bit은 bit 5, base64 인코딩
- **참고**: oxc도 `oxc_sourcemap` 크레이트를 자체 개발 (외부 의존 아님)

### Phase 5 (CLI) — 결정 완료

### D047: 설정 파일
- **결정**: tsconfig.json만 지원 (별도 zntc.config.json 없음)
- **이유**: 기존 TS 프로젝트와 호환성. tsconfig.json은 이미 표준. esbuild/oxc/SWC 모두 tsconfig.json 사용. 별도 설정 파일은 사용자 혼란만 야기
- **참고**: tsconfig.json의 extends, compilerOptions만 파싱. paths/baseUrl은 Phase 6(번들러)에서 활성화 (D010)

### D048: watch 구현 방식
- **결정**: polling 기본 + 플랫폼 네이티브 옵션 (추후)
- **이유**: Zig 표준 라이브러리에 fsevents/inotify 바인딩 없음. polling이 가장 이식성 높음. 성능이 필요하면 추후 플랫폼별 네이티브 추가. esbuild도 polling 폴백 있음

### D049: 출력 디렉토리 전략
- **결정**: rootDir/outDir 미러링 (tsc 방식)
- **이유**: rootDir 기준으로 소스 디렉토리 구조를 outDir에 복제. src/a/b.ts → dist/a/b.js. tsc/SWC와 동일한 동작. rootDir 미지정 시 모든 소스의 공통 조상 디렉토리를 자동 계산

### D050: stdin/stdout 프로토콜
- **결정**: 단순 파이프 (stdin → stdout, 추후 JSON-RPC)
- **이유**: `cat input.ts | zntc > output.js` 형태의 파이프 지원이 1순위. JSON-RPC는 에디터 통합 시 추가. esbuild도 단순 stdin/stdout 먼저, serve API 나중에 추가

### Semantic Analysis — 결정 완료

### D051: 파서 vs Semantic 패스 경계
- **결정**: 파서에 풍부한 컨텍스트 추적 (strict mode + async/generator/loop/switch), Semantic 패스에 스코프/심볼
- **이유**: 파서가 이미 아는 구문 컨텍스트(loop/function/switch)를 버리지 않음. break/continue/return 검증은 파서가 자연스럽게 처리. Semantic 패스는 "이름 해결" 관련(스코프/심볼/재선언/예약어)만 담당. oxc도 이 방식
- **파서 담당**: strict mode, async/generator/loop/switch 컨텍스트, break/continue/return 유효성
- **Semantic 담당**: 스코프 구축, 심볼 수집, 재선언 검증, 예약어 검증, 미선언 export 검증

### D052: 스코프 모델
- **결정**: 플랫 배열 + 부모 인덱스 (oxc 방식)
- **이유**: D004 인덱스 참조 원칙과 일관. 캐시 효율 좋음. use-after-free 없음. Phase 6(minifier/bundler)에서 스코프 정보 재사용 가능
- **비교**: 포인터 기반 트리(A)는 use-after-free 위험, 스택만(C)은 Phase 6 차단

### D053: 심볼 모델
- **결정**: 최소 심볼 (name + scope_id + kind + flags + declaration_span)
- **이유**: 재선언 검증에 필요한 최소 정보만. references(참조 추적)는 Phase 6(minifier/bundler)에서 추가
- **SymbolKind**: var/let/const/function/class/parameter/catch_binding/import_binding (8가지). 재선언 규칙이 kind별로 다르므로 세분화
- **D053a 이행 현황 (Phase 6 완료 후 재정리)**:
  - **`references: ArrayList(Reference)` 재도입 (RFC #1634 완료)**: 2026-03-21 `/simplify` 에서 제거됐던 구조를 per-reference 위치 기반 최적화의 전제로 재도입. `Reference { node_index, scope_id, symbol_id, stmt_idx, kind }` — analyzer 가 resolve 성공 시 append. `reference_count`/`write_count` scalar 는 hot path O(1) 캐시로 유지. `StmtInfo.referenced_symbols`, 후속 dead store/single-use inline 등이 이 배열을 소비한다. (단 mangler slot 할당은 scope-nesting 전환 이후 이 배열을 더 이상 입력으로 쓰지 않고 scope tree + scope_maps 로만 결정한다 — `references` 필드는 다른 consumer 호환용으로만 유지.)
  - **`is_exported`/`is_default_export` (#1633 완료)**: `analyzer.visitExportNamedDeclaration`/`visitExportDefaultDeclaration` 경로에서 대상 심볼에 세팅. 단일 파일 `--minify-identifiers` 경로의 export mangle 버그를 해소. 번들러는 여전히 `Module.export_bindings` + `linker.collectManglingCandidates` 를 entry-boundary 필터링의 권원으로 사용하며, 플래그는 단일 파일 mangler.shouldSkip 의 근거로 한정.
  - **후속**: `ReferenceFlags` bitset 으로 풍부화 (declare/type/value 구분) 는 별도 이슈로 관리 — `stmt_declared` 까지 제거해 analyzer 가 "references 하나" 만 보유하는 이상적 구조 도달 경로.

### D054: Strict Mode 추적
- **결정**: 파서에서 추적 ("use strict" directive + module mode)
- **이유**: directive는 구문 수준이므로 파서가 자연스럽게 처리. with문, 8진수 리터럴 등 strict 위반을 즉시 에러로 보고 가능. 함수 경계에서 strict 상태 저장/복원

### D055: Test262 early phase 통합
- **결정**: parse + early 통합 (is_negative_parse 하나로 처리)
- **이유**: ECMAScript에서 early error는 실행 전 검출 대상. 트랜스파일러 관점에서 parse/early 구분 불필요. oxc/SWC도 같은 파이프라인에서 처리

---

## 번들러 의사결정 요약 (D056~D079)

| # | 토픽 | 결정 | 참고한 번들러 | 배제한 방식 (이유) |
|---|------|------|-------------|-------------------|
| **D056** | 개발 전략 | 품질 먼저 → 속도 추가 | Rollup→Rolldown | esbuild/Bun 속도 먼저 (정교한 분석 끼워넣기 어려움) |
| **D057** | 최우선 구현 | 모듈 그래프 | 전체 공통 | — |
| **D058** | ESM 실행 순서 | DFS 후위 + 슬롯 예약 | Rollup, Rolldown | — |
| **D059** | 스코프 호이스팅 | Rollup 알고리즘 + Zig 속도 | Rolldown | webpack 래핑 (런타임 오버헤드), esbuild 보수적 (번들 품질 희생) |
| **D060** | 플러그인 | Rollup 호환 JS + Zig 네이티브 + WASM | Rolldown | esbuild IPC (느림), SWC WASM only (진입장벽) |
| **D061** | Arena | 파일당 1개, Phase 분리 불필요 | Bun | — |
| **D062** | WASM AST | 바이너리 우선 + ESTree 나중 | — | oxc JSON 직렬화 (병목) |
| **D063** | Tree-shaking | 점진적 (export→@__PURE__→사이드이펙트) | esbuild, Rolldown | — |
| **D064** | Conditional exports | import kind별 resolver 인스턴스 | Rolldown/oxc_resolver | esbuild (`module` 자동 제거 함정), webpack (기본값 없음) |
| **D065** | 순환 참조 | DFS + 경고 + 배열 스캔 | Rollup (알고리즘), Bun (구현) | esbuild (감지 안 함), SWC petgraph (과도) |
| **D066** | 에러 핸들링 | suggestion + step enum | esbuild (suggestion), Bun (step) | Rollup (전체 빌드 중단), webpack (문자열 기반) |
| **D067** | 워크스페이스 | MVP 제외, 심링크 충분 | 전체 (심링크 의존) | Bun 자체 패키지 매니저 (범위 과다) |
| **D068** | CJS/ESM 헬퍼 | `__` 프리픽스, 6개 핵심 헬퍼 | esbuild, Rolldown | SWC 인라인 (중복), webpack 축약 (가독성 희생) |
| **D069** | External 옵션 | 문자열 + `*` 글롭 | esbuild | Rolldown 정규식 (Zig에 엔진 없음, CLI에서 불편) |
| **D070** | 모듈 ID | `ModuleIndex = enum(u32)` | esbuild, Bun, Rolldown, SWC | Rollup 문자열 (해시맵 필요, 비교 O(n)) |
| **D071** | 소스맵 체이닝 | AST 직접 매핑 + 플러그인 collapse | Rolldown (~60줄) | Rollup 트리 (메모리 증가), Vite (JS 의존성) |
| **D072** | 청크 해싱 | 플레이스홀더 2단계, 닿을 수 있는 청크까지 해시 (Wyhash+hex) | Rolldown | xxhash128 (불필요), md4 (느림) |
| **D073** | 모듈 타입/에셋 | ModuleType enum + ParserAndGenerator | rspack | esbuild 로더 (확장 불가), Rollup 전부 플러그인 (DX 나쁨) |
| **D074** | CSS | B1 복사 → B3 Lightning CSS C ABI | Rolldown, Vite v8 | 자체 파서 (수개월), PostCSS (JS 전용) |
| **D075** | 개발 서버 | 번들 모드 + SSE → WebSocket HMR | esbuild --serve, Vite v8 방향 | 언번들 ESM (대형 프로젝트 느림, Vite도 전환 중) |
| **D076** | 그래프 순회 | DFS | Rollup, Rolldown, SWC | BFS (exec_index/순환 감지에 별도 알고리즘 필요) |
| **D077** | 병렬 파싱 | 싱글 MVP → Rolldown 슬롯 예약 | Rolldown | 처음부터 병렬 (동기화 버그 디버깅 고통) |
| **D078** | 그래프 저장 | 양방향 인접 리스트 | — (HMR 고려) | 순방향만 (HMR 역추적 비효율), 엣지 배열 (O(1) 접근 불가) |
| **D079** | Import 추출 | (현행) 파서 inline scan — #919 로 AST 재순회 제거. 원안=파싱 후 AST 순회 | Rollup, Rolldown | — |
| **D080** | 옵션 스펙 + 플러그인 | Rollup 수준 옵션 + 함수 포인터 PluginDriver | Rolldown (pre-sort) | 문자열 라우팅 (오타), 매크로 (Zig 불가), trait (장황) |
| **D081** | Resolver 구조 | 3계층 (resolver + cache + plugin) | Rolldown/oxc | 단일 파일 (커지면 가독성↓), 기능별 5개+ (오버엔지니어링) |

---

### D056: 번들러 개발 전략
- **결정**: 품질 먼저 → 속도 추가 (방법 B)
- **비교**: 방법 A(속도 먼저, esbuild/Bun) vs 방법 B(품질 먼저, Rollup→Rolldown)
- **이유**: 속도 최적화된 구조에 정교한 분석을 끼워넣기 어려움 (esbuild가 tree-shaking 개선 못 하는 이유). 반대로 정확한 알고리즘을 Zig/Arena/SIMD로 빠르게 만드는 건 인프라 최적화로 가능. ZNTC 파서가 이미 정확도 우선(Test262 99%+)으로 만들어졌으므로 방법 B가 자연스러움.

### D057: 모듈 그래프 최우선
- **결정**: 모듈 그래프가 번들러의 최우선 구현 대상
- **이유**: tree-shaking, code splitting, 스코프 호이스팅, HMR, 증분 재빌드 전부 모듈 그래프 위에서 동작. 그래프 없이는 나머지 기능 구현 불가. 구현 순서: 모듈 해석 → 모듈 그래프 → 단일 번들 → 스코프 호이스팅 → tree-shaking → code splitting.
- **참고**: Rollup `src/Graph.ts`, Rolldown `crates/rolldown/src/module_loader/`

### D058: ESM 실행 순서 보장
- **결정**: 모듈 그래프 설계 시점에 ESM 실행 순서를 보장하는 구조 확립
- **이유**: 나중에 끼워넣기 어려움. 병렬 파싱(속도) + 순서 보장(정확도)을 양립하려면 그래프에 슬롯을 import 순서대로 예약하고, 파싱은 병렬로 하되 슬롯 순서가 실행 순서를 결정하는 설계 필요. Rollup의 DFS 후위 순서 알고리즘(~100줄) 참고. Rollup 자체도 "현재 알고리즘이 불완전"이라 인정하므로, 더 정교한 설계 여지 있음.
- **참고**: Rollup `src/utils/executionOrder.ts`, Rolldown의 슬롯 예약 방식

### D059: 스코프 호이스팅 방식
- **결정**: Rolldown식 (Rollup 알고리즘 + 네이티브 속도)
- **비교**: Webpack식 래핑(A) vs esbuild식 보수적 호이스팅(B) vs Rolldown식 정교한 호이스팅(C)
- **이유**: 안정성과 성능 둘 다 추구 (방법 B 전략). Rollup이 10년간 검증한 알고리즘으로 안정성 확보, Zig 네이티브로 성능 확보. 보수적 폴백(esbuild)은 번들 품질을 희생. 래핑(Webpack)은 런타임 오버헤드.
- CJS 모듈은 래핑 폴백 (호이스팅 불가), 순환 참조는 Rollup 알고리즘으로 처리

### D060: 플러그인 시스템
- **결정**: Rolldown 방식 — Rollup 호환 JS 플러그인 + Zig 네이티브 + WASM (3층)
- **비교**: esbuild(Go↔JS IPC, 느림) vs SWC(WASM only, Rust 필수) vs Rolldown(Rollup 호환 + 네이티브)
- **이유**: Rollup 호환으로 Day 1부터 기존 생태계 활용 가능 (수천 개 플러그인). 성능 중요한 내장 기능(resolve, commonjs)은 Zig 네이티브. SWC처럼 WASM only로 가면 진입장벽 높고 생태계 부족.
- **구현**: 내부 Plugin 인터페이스 하나 + 어댑터 3개 (ZigPlugin/JsPlugin/WasmPlugin). 번들러 코드는 Plugin 인터페이스만 사용.
- **JS 플러그인**: N-API로 같은 프로세스에서 호출 (esbuild의 IPC 문제 없음)
- Rollup 핵심 훅: resolveId, load, transform (3개만 알면 대부분 구현 가능)

### D061: Arena Allocator 도입 전략
- **결정**: 번들러 전에 1~3단계 완료, 4단계는 번들러와 동시
- **이유**: 번들러 후 도입 시 변경 범위 3배. `std.heap.ArenaAllocator` 사용하면 `std.mem.Allocator` 인터페이스 동일하므로 기존 코드 변경 최소.
- **설계(원안)**: Arena = 소유권 경계. 각 모듈(Parser/Transformer/Codegen)은 할당만 수행, 해제는 호출자가 Arena 단위로. Phase별 Arena 분리 (parse arena → transform arena → codegen arena). 번들러에서는 파일별 독립 Arena로 멀티스레드 lock-free 달성.
- **현행화 (2026-06-15)**: Phase별 Arena 분리는 **폐기**됐다. Scanner 의 comments/line_offsets 를 Codegen 이 마지막에 참조하므로 phase 별로 일찍 해제할 수 없고, RFC_TRANSFORMER_OWN_AST 이후 `parser.ast` 와 `transformer.ast` 가 동일 instance(clone 회피)라 회수할 영역 자체가 없다. 따라서 **파일당 단일 Arena**(`var arena ...; defer arena.deinit();`)로 환원됐다 (`transpile.zig`). "파일별 독립 Arena 로 멀티스레드 lock-free" 는 그대로 유효. CLAUDE.md 의 "성공 경로에서 `arena.deinit()` 명시 호출 금지, `defer arena.deinit()` 하나로 충분" 규칙과 일치.
- **번들러 보충 (2026-12-26)**: 번들러는 파일 하나를 읽는 동안(파싱·의미 분석·변환) 임시 Arena 를 쓰고, 끝나면 모듈이 가리키는 것만 모듈 Arena 로 옮긴 뒤 임시 Arena 를 통째로 버린다(`parse_module.zig` 의 `keepResult`, `src/util/relocation.zig`). 이유: 모듈 Arena 는 모듈만큼 오래 사는데, 읽는 데 쓴 메모리가 남는 결과의 여러 배였다. 위의 "phase 별로 일찍 해제할 수 없다" 는 그대로다 — 뒤에서 쓰는 comments·line_offsets 도 결과에 들어 있어 함께 옮겨진다. 파일 하나만 다루는 `transpile.zig` 는 계속 단일 Arena 를 쓴다.
- **단계**: 1) Parser (하루), 2) Semantic Analyzer, 3) Transformer/Codegen, 4) 번들러 파일별 Arena

### D062: WASM AST API 직렬화
- **결정**: 바이너리 우선 + ESTree 변환 나중에 (둘 다 제공)
- **이유**: 24B 고정 노드 + u32 인덱스가 WASM 메모리에서 직접 접근 가능 (직렬화 비용 0, ZNTC만의 차별점). ESTree는 JS 래퍼로 바이너리 위에 변환 계층 추가. oxc는 JSON 직렬화로 병목 발생.

### D063: 트리쉐이킹 수준
- **결정**: 점진적 (보수적 → 정교)
- **이유**: false positive(잘못된 제거) 위험을 단계별로 격리. 사용자 입장에서 "빌드는 되는데 런타임 깨짐"이 최악. 보수적으로 시작하면 이 위험 없음. esbuild/Rolldown도 같은 전략.
- **1단계** (번들러 MVP): export 사용 추적 + `sideEffects` 필드 (~300줄, 2~3일)
- **2단계**: `@__PURE__` 활용 + 미사용 함수 선언 제거
- **3단계** (프로덕션 전): 함수 본문 사이드이펙트 분석, 참조 그래프 (Rollup 수준)

### D064: package.json conditional exports 처리
- **결정**: Rolldown 방식 — import kind별 resolver 인스턴스 분리
- **비교**: esbuild(3개 맵, 커스텀 조건 시 `module` 자동 제거 함정) vs webpack(기본값 없이 전체 대체, DX 나쁨) vs SWC(exports 미흡, main/module/browser 필드 중심) vs Rolldown/oxc_resolver(kind별 인스턴스, 조건 고정)
- **이유**: resolver 생성 시 조건 세트를 고정하면 resolve 호출마다 분기 없음(성능). ESM/CJS/CSS 각각 다른 조건 필요한 건 스펙상 사실. Zig에서도 구조체 3~4개로 자연스럽게 구현.
- **설계**:
  - `resolver_import`: `["import", "module", "browser"|"node"(플랫폼별), "default"]`
  - `resolver_require`: `browser`/`neutral` 은 `["require", "module", "browser"(플랫폼별), "default"]`, `node` 는 `["require", "node", "default"]`
  - `react_native` 는 양쪽 모두 `module` 없이 `react-native` 와 `import`/`require` 만 (Metro 와 같게)
  - **`require()` 에도 `module` 을 넣은 이유 (현행화 2026-12-26)**: 같은 패키지를 한쪽은 `import`, 다른 쪽은 `require()` 로 가져오면 조건이 다를 때 ES 모듈 파일과 CommonJS 파일이 둘 다 들어간다. 크기가 두 배가 되고, 상태를 가진 패키지는 둘로 갈라진다(`instanceof`·Context·전역 저장소가 서로 모름). `module` 은 번들러만 읽는 조건이라 `import` 와 `require()` 를 한 파일로 모으는 용도다. 대신 이런 패키지의 `require('x')` 는 `module.exports` 가 아니라 ES 모듈의 namespace(`{ __esModule: true, default, … }`)를 준다. esbuild·Rolldown·Rspack 도 같다
  - `resolver_css`: prefer_relative=true
  - 커스텀 조건은 추가 방식 (Rollup처럼), `module` 절대 자동 제거 안 함
  - TS 확장자 매핑: `.js`→`[.js, .ts, .tsx]` (Rolldown 방식)
  - `default`는 항상 마지막 (Node.js 스펙)
- **main fields 우선순위 (현행화 2026-06-15)**: `--platform` 별로 분기한다 (`resolve_cache.zig` `defaultMainFieldsFor`).
  - `node` / `neutral`: `module` → `main` (ESM 우선 — `--platform=node` 도 esbuild 와 달리 ESM 경로를 먼저 시도)
  - `browser`: `browser` → `module` → `main`
  - `react_native`: `react-native` → `browser` → `main`
  - **예외 없음 (2026-12-26)**: `main` 이 개발용과 배포용 파일을 고르기만 하는 작은 CommonJS 파일이면 `module` 보다 `main` 을 먼저 쓰던 예외(#3289)를 없앴다. 이미 줄여 놓은 배포용 파일이 있는 mobx 6 을 작게 하려던 것이었다. 그러나 쓰지 않는 이름을 하나도 뺄 수 없어 `import { getIn } from 'formik'` 이 30 kB 대신 62 kB 였고, `module` 을 적은 패키지에서 다른 파일이 나오는 번들러는 ZNTC 뿐이었다. mobx 6 은 `import *` 만 커지고 이름을 골라 쓰면 gzip 이 작아진다
  - 이유: `node`/`neutral` 의 ESM 우선은 dual-package 라이브러리(fp-ts/lodash-es/effect)에서 cross-module DCE 가 훨씬 깊게 들어가 번들 크기 이점이 크기 때문 (fp-ts 70KB → 2.4KB). `browser`/`react_native` 는 각 플랫폼의 관용 필드를 앞에 둔다. 사용자 가시 동작은 `CONFIG.md` "main fields" 섹션 참조.
- **참고**: `references/rolldown/crates/rolldown_resolver/src/resolver_config.rs`, `references/bun/src/resolver/package_json.zig`

### D065: 순환 참조 처리
- **결정**: Rollup 알고리즘 + Bun 구현 패턴
- **비교**: esbuild(감지 안 함, const→var 변환으로 회피) vs SWC(petgraph 전이 폐포, 메모리 O(n²)) vs webpack(플러그인 위임) vs Rollup(DFS + 부모 체인 역추적, ~100줄) vs Bun(배열 스캔, defer 정리)
- **이유**: Rollup이 10년간 검증한 알고리즘이 가장 신뢰할 수 있음. Bun의 "작은 배열 스캔"이 Zig에 딱 맞음 — 순환 경로는 보통 3~5개 모듈이라 O(n²)이 해시맵보다 빠르고, defer로 스택 정리가 Zig 관용구. 경고(에러 아님)가 맞음 — d3, three.js 등 실제 프로젝트에 순환 흔함.
- **배제 이유**:
  - esbuild: 감지 안 하면 사용자가 문제를 모름. const→var는 의미 변경이라 위험
  - SWC: petgraph는 Rust 전용. 전이 폐포 O(n²) 메모리는 MVP에 과도
  - webpack: 핵심 기능을 외부 플러그인에 맡기면 안 됨
- **설계**:
  - DFS 시 `visited` + `in_stack` 배열로 순환 감지
  - 순환 발견 시 `cycle_group: u32` 부여, 경고 emit
  - 순환 그룹 내: re-export 축약 비활성화, 원본 import 순서 보존
  - const/let 의미 유지 (esbuild 방식 거부)
- **참고**: `references/rollup/src/utils/executionOrder.ts`, `references/bun/src/bundler/LinkerContext.zig`

### D066: 번들러 에러 핸들링
- **결정**: esbuild의 suggestion + Bun의 step enum + ZNTC 기존 Diagnostic 확장
- **비교**: Rollup(파싱 에러 시 전체 빌드 중단) vs SWC(miette/anyhow, Rust 전용) vs webpack(구조화 안 된 문자열) vs esbuild(suggestion 포함, 파일별 독립) vs Bun(step enum, Logger.Log 중앙 수집)
- **이유**: esbuild의 suggestion이 DX에서 압도적. Bun의 `step: Step` enum (read_file/parse/resolve)이 디버깅에 결정적.
- **현행화 (2026-06-15)**: ZNTC 에는 typo-detector 가 없어 `suggestion` 은 *교정된 이름*("Did you mean ...")이 아니라 미해결 specifier 또는 조언 문장이다. 따라서 번들러 진단 렌더링은 "Did you mean" 프레이밍 대신 중립 `hint:` 로 출력한다 (구 "Did you mean './foo.js'?" 프레이밍은 폐기). `src/levenshtein.zig` 는 현재 Zig 측 호출처가 없다.
- **배제 이유**:
  - Rollup: 파싱 에러 하나로 전체 빌드 중단은 대형 프로젝트에서 불편
  - SWC: miette는 Rust 전용 에코시스템, Zig에서 재현 불필요
  - webpack: 문자열 기반 에러는 프로그래밍적 처리 어려움
- **설계**:
  ```
  BundlerDiagnostic {
      code: ErrorCode,         // UNRESOLVED_IMPORT, MISSING_EXPORT, CIRCULAR_DEPENDENCY...
      severity: Severity,      // error, warning, info
      message: []const u8,
      file_path: []const u8,
      span: Span,              // 기존 ZNTC Span 재사용
      step: Step,              // resolve, parse, transform, link
      suggestion: ?[]const u8, // 조언 문장/미해결 specifier (중립 hint 로 렌더, "Did you mean" 아님)
      notes: []Note,           // 보조 위치 ("opened here", "defined here")
  }
  ```
  - 파싱 에러: 해당 모듈만 실패, 나머지 그래프 계속 빌드
  - 모듈 못 찾음: 경로형(`./`)이면 에러, bare specifier면 경고+external
  - 에러 누적 후 마지막에 일괄 출력
- **참고**: `references/esbuild/internal/resolver/resolver.go`, `references/bun/src/bundler/ParseTask.zig`, `references/bun/src/logger.zig`

### D067: 워크스페이스/모노레포
- **결정**: MVP에서 제외, 심링크 지원으로 충분
- **비교**: Bun(자체 패키지 매니저로 워크스페이스 감지) vs 나머지 6개 도구(전부 심링크에 의존)
- **이유**: 7개 도구 중 모노레포를 특별 처리하는 건 Bun뿐 (자체 패키지 매니저 내장이라 가능). esbuild, Rollup, Rolldown, webpack, SWC 전부 심링크에 의존. 심링크 + preserveSymlinks + realpath 캐시면 npm/yarn/pnpm 워크스페이스 전부 동작.
- **배제 이유**:
  - 자체 패키지 매니저: 범위가 너무 큼
  - 워크스페이스 자동 감지: 심링크가 이미 해결
  - Yarn PnP 우선 지원: 사용률 대비 구현 비용이 안 맞음
- **설계**:
  - resolver에 `resolveRealPath()` + 캐시 (Bun의 entry.cache.symlink 패턴)
  - `preserveSymlinks: bool` 옵션
  - Yarn PnP: 번들러 MVP 이후, resolver에 분기 추가
- **참고**: `references/bun/src/resolver/resolver.zig`, `references/esbuild/internal/resolver/resolver.go`

### D068: CJS ↔ ESM 상호운용 런타임 헬퍼
- **결정**: `__` 프리픽스 + esbuild/Rolldown 호환 헬퍼 함수 주입
- **비교**: esbuild/Rolldown(`__toESM` 등 헬퍼 주입) vs Rollup(`_interopDefault` 등) vs webpack/rspack(`__webpack_require__.*` 축약 프로퍼티) vs SWC(헬퍼 없이 AST 직접 변환, 인라인)
- **이유**: esbuild/Rolldown과 동일한 `__` 프리픽스로 사용자 친숙도 확보. 디버깅 시 `__toESM` 검색하면 esbuild 문서도 참고 가능. SWC처럼 인라인하면 파일마다 같은 코드 반복으로 번들 크기 증가. webpack의 `.n`/`.t` 축약은 가독성 희생.
- **배제 이유**:
  - `__zntc_` 고유 프리픽스: 이름이 길고 생태계에서 낯섦. 실무에서 번들러 출력 간 충돌은 발생하지 않음
  - SWC 인라인: 헬퍼 코드가 파일마다 중복. tree-shaking 불가
  - webpack `__webpack_require__.*`: 프로퍼티 기반 축약은 스코프 호이스팅과 맞지 않음 (Rollup 방식 추구)
- **핵심 헬퍼 목록**:
  - `__commonJS(cb, mod)` — CJS 모듈을 클로저로 래핑, require() 함수 반환
  - `__esm(fn, res)` — ESM 코드 lazy 초기화
  - `__toESM(mod, isNodeMode, target)` — CJS→ESM 변환 (__esModule 플래그 체크, default 처리)
  - `__toCommonJS(mod)` — ESM→CJS 변환 (__esModule 프로퍼티 추가)
  - `__export(target, all)` — ESM exports를 Object.defineProperty getter로 구현
- **현행화 (2026-06-15)**: 실제로 emit 되는 핵심 헬퍼는 위 5개(`__commonJS`/`__esm`/`__toESM`/`__toCommonJS`/`__export`)다. 원안의 6번째 `__reExport(target, mod, secondTarget)` 은 별도 헬퍼로 emit 되지 않고 `export * from` 처리를 `__copyProps(<ns>, <req>())` 로 인라인한다 (esbuild `__reExport(ns, __toESM(require()))` 에 대응). 즉 `__reExport` 라는 이름의 런타임 함수는 코드에 없다.
- **구현**: Rolldown처럼 runtime-base.js에 헬퍼 정의, 사용된 헬퍼만 번들에 포함 (비트플래그로 추적)
- **참고**: `references/esbuild/internal/runtime/runtime.go`, `references/rolldown/crates/rolldown/src/runtime/runtime-base.js`

### D069: 외부 모듈(external) 옵션 스펙
- **결정**: esbuild 방식 — 문자열 배열 + `*` 글롭. N-API 단계에서 Rollup 호환 (정규식/함수) 추가
- **비교**: esbuild(문자열+글롭만, 가장 단순) vs Rollup/Rolldown(문자열+정규식+함수) vs webpack(문자열+정규식+함수+오브젝트 매핑+externalsPresets, 가장 복잡)
- **이유**: CLI/JSON 설정에서는 문자열+글롭이면 충분. `react`, `@mui/*`, `node:*` 전부 커버. Zig에 정규식 엔진 불필요 — N-API 단계에서 JS 쪽이 정규식/함수를 평가하고 bool만 전달하면 됨.
- **설계**:
  - CLI: `--external react --external '@mui/*' --external 'node:*'`
  - 글롭 매칭: `*`는 `/` 제외 모든 문자. `@mui/*`는 `@mui/material` 매칭, `@mui/icons/foo`는 불매칭
  - `node:*` 빌트인: 플랫폼이 node이면 자동 external (옵션 없이도)
  - resolve 실패 시: 경로형(`./`, `../`)이면 에러, bare specifier면 경고+external (D066과 일관)
  - N-API 단계: `external: (string | RegExp | Function)[]` Rollup 호환 시그니처 지원
- **참고**: `references/esbuild/pkg/api/api.go` (External []string)

### D070: 모듈 ID 체계
- **결정**: u32 정수 인덱스 (`ModuleIndex = enum(u32)`)
- **비교**: 정수 인덱스(esbuild/Bun/Rolldown/SWC) vs 파일 경로 문자열(Rollup) vs 해시(webpack 빌드 시 변환)
- **이유**: 기존 ZNTC 패턴(`NodeIndex`, `SymbolId`, `ScopeId` 전부 u32 enum)과 일관. 배열 O(1) 접근, 정수 비교 1명령어, 4바이트. 문자열 ID는 해시맵 필요 + 비교 O(n). u16은 monorepo에서 node_modules 포함 시 65,535 초과 가능성 있고, 구조체 패딩으로 절약 효과 없음.
- **설계**:
  ```
  ModuleIndex = enum(u32) { none = maxInt(u32), _ }
  modules: ArrayList(Module)           // modules.items[@intFromEnum(id)]
  path_to_module: StringHashMap(ModuleIndex)  // resolve 캐시
  ```
- **참고**: `references/bun/src/bundler/Graph.zig` (Index), `references/rolldown/crates/rolldown_common/src/types/module_idx.rs`

### D071: 소스맵 체이닝
- **결정**: 자체 파이프라인은 AST span 직접 매핑 + 플러그인은 collapse_sourcemaps() 합성
- **비교**: esbuild(인라인 리맵핑만, 플러그인 제한적) vs Rollup(Source/Link 트리, ~270줄) vs Rolldown(lookup 테이블, ~60줄) vs Vite(`@jridgewell/remapping` JS 외부 의존)
- **이유**: ZNTC는 파이프라인 전체를 소유하므로 자체 변환은 중간 소스맵 불필요 (이미 D046에서 설계). 하지만 Rollup 호환 플러그인 시스템(D060)을 목표로 하므로, 플러그인 transform 시 소스맵 체이닝을 처음부터 설계해야 함.
- **배제 이유**:
  - esbuild 인라인만: 플러그인이 제한적이라 가능한 것. ZNTC는 Rollup 호환 플러그인을 목표로 하므로 부족
  - Rollup 트리 구조: 플러그인 체인 깊어질수록 메모리 증가. Rolldown이 lookup 테이블로 단순화한 이유 있음
  - Vite `@jridgewell/remapping`: JS 외부 의존성, Zig에서 사용 불가
- **설계**:
  - 자체 파이프라인: AST span → codegen 시 원본 위치 직접 매핑 (중간 소스맵 없음)
  - 플러그인: TransformResult에 소스맵 포함 → collapse_sourcemaps()로 VLQ 역추적 합성 (~200줄)
  ```
  TransformResult = struct {
      code: []const u8,
      map: ?SourceMap,  // 플러그인이 반환하면 체이닝
  }
  ```
- **참고**: `references/rolldown/crates/rolldown_sourcemap/src/lib.rs`, `references/esbuild/internal/sourcemap/sourcemap.go`

### D072: 청크 네이밍/해싱
- **현재 결정 (2026-12-26)**: `[name]-[hash].js`. 이름의 해시는 **그 파일과, 거기서 닿을 수 있는 모든 청크**의 내용을 담는다(`emission/chunk_hashes.zig`). Wyhash, 8자 hex.
  - 같은 이름이면 내용이 같다. 청크 안에는 다른 청크의 이름이 들어 있어서, 자기 글자만 해시하면 지연 페이지가 바뀔 때 진입 파일은 내용이 바뀌고도 이름이 그대로였다. 옛 파일을 캐시에 가진 브라우저는 서버에 없는 페이지를 요청해 앱이 멈춘다(0.1.10까지).
  - 바뀐 청크에 닿지 못하는 청크는 이름이 그대로다.
  - 서로 import 하는 청크들은 상대의 해시를 기다릴 수 없으므로, 이름을 뺀 글자를 함께 해시하고 하나가 바뀌면 모두 바뀐다. esbuild와 Rolldown도 같다.
  - 자산, 워커, 시트의 이름은 청크를 해시하기 전에 정해지므로 청크의 글자에 이미 들어 있다. 소스맵의 이름은 청크 이름을 따라간다. 소스맵의 내용은 해시에 넣지 않는다: 주석만 고쳤을 때 스크립트를 다시 받게 하지 않는다.
- **결정(원안)**: Rolldown 호환 `[name]-[hash].js` + xxhash64 + base64url + 플레이스홀더 2단계
- **비교**: esbuild(xxhash64, goroutine별 격리) vs Rollup/Rolldown(xxhash128, 플레이스홀더 `!~{idx}~`) vs webpack/rspack(md4→xxhash64 전환 중, `[contenthash]`)
- **이유**: `[hash]` = content hash (Rollup/Rolldown/esbuild 공통). Zig 표준 라이브러리 내장 해시로 외부 의존성 0. Rolldown 플레이스홀더 방식이 순환 import 해시 문제를 우아하게 해결.
- **배제 이유**:
  - xxhash128: xxhash64로 충분 (충돌 확률 무시 가능). 128비트는 해시 길이만 늘림
  - md4/sha256: 느림. webpack도 xxhash64로 전환 중
  - esbuild goroutine 격리: Go에 최적화된 설계. Zig에서는 플레이스홀더가 더 자연스러움
- **설계**:
  - 기본 패턴: `[name]-[hash].js` (entry/chunk), `assets/[name]-[hash][ext]` (asset)
  - 해시: Wyhash, 8자 hex. (원안은 xxhash64 + base64url 였으나 미반영)
  - 2단계: 코드젠 시 플레이스홀더 삽입 → 전체 청크 완성 후 해시 계산 → 치환
  - 사용자 설정: `entryFileNames`, `chunkFileNames`, `assetFileNames` (Rollup 호환)
- **참고**: `references/rolldown/crates/rolldown_utils/src/hash_placeholder.rs`, `references/esbuild/internal/xxhash/`

### D073: 모듈 타입 + 에셋 처리
- **결정**: rspack의 ModuleType enum + ParserAndGenerator 트레이트 패턴
- **비교**: esbuild(고정 6종 로더, 확장 불가) vs Rollup(전부 플러그인, 내장 없음) vs Rolldown(내장 최소 + 플러그인) vs rspack(ModuleType enum + Custom + register_parser_and_generator_builder) vs webpack(문자열 타입 + 훅)
- **이유**: 하나의 인터페이스(ParserAndGenerator)로 JS, JSON, CSS, asset, WASM, 커스텀 전부 처리. rspack에서 CSS 플러그인이 에셋과 동일한 구조로 동작하는 것이 증명. 사용자가 `.graphql`, `.mdx` 등 커스텀 타입을 플러그인으로 추가 가능.
- **배제 이유**:
  - esbuild 로더: 고정 6종, 사용자 확장 불가. 플러그인 시스템(D060) 목표와 충돌
  - Rollup 전부 플러그인: JSON 같은 기본 타입도 플러그인 필요 → DX 나쁨
  - webpack 문자열 타입: 타입 안전성 없음. enum이 Zig에 더 적합
- **설계**:
  ```
  ModuleType = enum { javascript, json, css, asset, asset_inline, asset_resource, asset_source, custom }

  ParserAndGenerator = struct {
      parseFn: *const fn(*ParseContext) Error!ParseResult,
      generateFn: *const fn(*GenerateContext) Error!GenerateResult,
      sizeFn: *const fn(*Module) usize,
  }
  ```
  - 내장: JS (파서+트랜스포머+코드젠 재사용), JSON (키별 named export + tree-shake), asset (auto inline/emit, 8KB 임계값)
  - 플러그인: `registerParserAndGenerator(type, impl)` 로 확장
  - JSON tree-shaking: Rolldown 방식 (키별 named export, 미사용 키 제거)
- **참고**: `references/rspack/crates/rspack_plugin_asset/src/lib.rs`, `references/rspack/crates/rspack_core/src/parser_and_generator.rs`

### D074: CSS 번들링
- **결정**: Phase B1 최소 CSS (JS에서 import 해석 + 출력 복사) + Phase B3 Lightning CSS C ABI 연동
- **비교**: esbuild(자체 CSS 파서 ~20파일, 풀 내장) vs Rolldown(기본 CSS + Lightning CSS 미니파이) vs Vite(PostCSS→Lightning CSS 전환 중) vs rspack(내장 Rust CSS) vs Rollup(플러그인 전용)
- **이유**: CSS 파서 자체 구현은 규모가 매우 큼 (esbuild ~20파일). CSS 스펙은 JS만큼 복잡하고 벤더 프리픽스, CSS Modules, 중첩 등 끝이 없음. Lightning CSS가 C API 제공 → Zig `@cImport`로 호출 가능. Vite v8도 Lightning CSS 기본 전환.
- **배제 이유**:
  - 자체 CSS 파서: 구현 수개월. 번들러 핵심이 아닌 곳에 리소스 낭비
  - PostCSS: JS 런타임 필요. Zig에서 사용 불가
  - 플러그인 전용: 기본 CSS 처리도 못 하면 사용자 경험 나쁨
- **설계**:
  - B1: `import './style.css'` → 모듈 그래프에 CSS 노드 (ModuleType.css) → 출력에 복사
  - B3: Lightning CSS C ABI로 @import 해석, CSS Modules, 미니파이, 벤더 프리픽스
  - D073의 ParserAndGenerator로 CSS 처리 등록 (rspack과 동일 구조)
- **참고**: `references/esbuild/internal/css_parser/` (규모 참고), Lightning CSS C API

### D075: 개발 서버
- **결정**: 번들 개발 모드 (esbuild --serve) + SSE 라이브 리로드 → 이후 WebSocket HMR
- **비교**: Vite(언번들 ESM→v8에서 번들로 전환 중) vs esbuild(전체 리빌드+SSE, HMR 없음) vs webpack-dev-server(Express+WebSocket+증분) vs Turbopack(증분 번들+WebSocket) vs Bun(자체 HTTP+WebSocket)
- **이유**: Vite조차 v8에서 번들 개발 모드로 전환 중 — 언번들 ESM은 대형 프로젝트에서 네트워크 요청 폭발 (Vite 팀: 3배 빠른 시작, 10배 적은 요청). ZNTC가 Zig 네이티브로 빌드 빠르면 전체 리빌드도 충분. SSE가 WebSocket보다 단순 (단방향 충분).
- **배제 이유**:
  - 언번들 ESM (Vite v7): 대형 프로젝트에서 느림 (Vite 팀 자체 인정). 모듈 그래프+on-demand transform 파이프라인이 번들러보다 복잡해짐
  - WebSocket HMR 먼저: 모듈 그래프 diff, HMR boundary 탐색, React Fast Refresh 통합 등 복잡도 높음. SSE로 시작 후 업그레이드
  - webpack-dev-server: Express+sockjs 스택이 JS 전용
- **설계**:
  - B2: Zig `std.http.Server`로 번들 출력 서빙 + SSE 변경 감지 → 브라우저 전체 리로드
  - B3: WebSocket 업그레이드 + 모듈 단위 HMR + React Fast Refresh
- **참고**: `references/esbuild/pkg/api/serve_other.go`, `references/vite/packages/vite/src/node/server/`

### D076: 모듈 그래프 순회 방식
- **결정**: DFS (깊이 우선) — 싱글스레드 MVP, 이후 병렬 파싱 추가
- **비교**: DFS(Rollup/Rolldown/SWC) vs BFS(esbuild, goroutine 병렬에 최적화)
- **이유**: DFS 후위 순서가 곧 ESM 실행 순서 (D058). 순환 참조 감지가 DFS 스택에서 공짜 (D065). BFS는 별도 위상 정렬 + 순환 감지 알고리즘 필요. 시간복잡도는 둘 다 O(V+E)로 동일.
- **배제 이유**:
  - BFS: esbuild가 쓰는 이유는 Go goroutine 병렬 파싱에 BFS 큐가 자연스러워서. Zig에서는 DFS가 더 단순하고, exec_index + 순환 감지가 한 패스에 끝남
- **설계**:
  - MVP: 싱글스레드 DFS. 정확한 그래프 먼저 (D056 품질 먼저 전략)
  - 이후: 프로파일링 후 파싱이 병목이면 병렬 추가
  - DFS 한 패스로: import 추출 → 의존성 재귀 방문 → 후위 순서로 exec_index → 순환 감지

### D077: 병렬 파싱 전략
- **결정**: 싱글스레드 MVP → 프로파일링 후 Rolldown 슬롯 예약 방식으로 병렬화
- **비교**: esbuild(goroutine BFS, 처음부터 병렬) vs Rolldown(슬롯 예약 + 스레드 풀) vs Rollup(싱글스레드, 10년간 충분) vs SWC(petgraph 싱글)
- **이유**: 싱글스레드 DFS가 정확하면 병렬은 스레드 풀 + 슬롯 예약만 추가하면 됨. Module.state `reserved→parsing→ready`가 이미 설계되어 슬롯 예약 패턴 지원. 대부분의 프로젝트에서 병목은 파싱이 아니라 파일 I/O.
- **배제 이유**:
  - 처음부터 병렬 (esbuild): 정확성 검증이 어려움. 동기화 버그는 재현이 어렵고 디버깅이 고통. 품질 먼저 전략(D056)과 충돌
  - 영원히 싱글: 대형 모노레포(수천 파일)에서 파싱이 병목이 될 수 있음. 옵션은 열어둬야 함
- **Rolldown 슬롯 예약 패턴**:
  1. import 발견 → 그래프에 슬롯 예약 (import 순서대로, 싱글스레드)
  2. 예약된 모듈들을 `std.Thread.Pool`에서 병렬 파싱 (파일별 Arena, lock-free)
  3. 파싱 완료 → 슬롯에 AST 채움 → 새 import 발견 → 다시 슬롯 예약
  4. 모든 파싱 완료 후 DFS 후위로 exec_index 부여 (싱글스레드)
  - 슬롯 예약 순서가 import 순서를 보장 → exec_index가 ESM 실행 순서 보장
- **참고**: `references/rolldown/crates/rolldown/src/module_loader/`, `references/rollup/src/utils/executionOrder.ts`

### D078: 모듈 그래프 저장 방식
- **결정**: 양방향 인접 리스트 (dependencies + importers)
- **비교**: 순방향만(A, esbuild/Rolldown/Bun) vs 별도 엣지 배열(B) vs 양방향(C)
- **이유**: HMR에서 "이 파일 바뀌면 누가 영향받나?" 역추적이 필수. 나중에 역방향 맵을 빌드하면 그래프 변경 시마다 재빌드해야 하는데, 양방향이면 항상 최신. 메모리 차이는 모듈 수천 개 × u32 인덱스라 무시 가능.
- **배제 이유**:
  - 순방향만: HMR/watch에서 매번 역방향 맵 재빌드 필요. 증분 재빌드 시 비효율
  - 별도 엣지 배열: 특정 모듈의 의존성 찾으려면 배열 스캔 필요. 인접 리스트가 O(1) 접근
- **설계**:
  ```
  Module = struct {
      dependencies: []ModuleIndex,    // 내가 import하는 것 (순방향)
      importers: []ModuleIndex,       // 나를 import하는 것 (역방향)
      dynamic_imports: []ModuleIndex, // 동적 import (별도)
  }
  ```
  - 모듈 추가 시 양쪽 동시 업데이트: `A.dependencies.append(B)` + `B.importers.append(A)`
  - 헬퍼 함수로 캡슐화하여 불일치 방지

### D079: import 추출 방식
- **결정(원안)**: 파싱 후 AST 순회 (방법 B), 파서에서 수집(A)은 배제
- **현행화 (2026-06-15)**: 실제로는 **방법 A (파서 inline scan)** 로 전환됐다 (#919, AST 재순회 제거). `enable_scan=true` 일 때 파서가 파싱 중 `scan_import_records`/`scan_export_bindings` 를 채운다 (`parser/module.zig` + `bundler/domain/dependency/import_scanner.zig` + `parser/scan_results.zig`). 원안의 "관심사 분리" 우려보다 별도 O(N) AST 재순회 제거 이득이 커서 의도적으로 변경됨. (ROADMAP "파서 inline scan ✅ 완료" 와 일치.)
- **비교**: 파서에서 바로 수집(A, esbuild/Bun) vs 파싱 후 AST 순회(B, Rollup/Rolldown)
- **참고**: `parser/scan_results.zig` (`ScanImportRecord`/`ScanExportBinding`), `bundler/domain/dependency/import_scanner.zig`

### D080: 번들러 옵션 스펙 + 플러그인 훅 포인트
- **결정**: Rollup/Rolldown 수준 옵션 세트. 플러그인 훅 포인트는 처음부터 설계에 포함.
- **비교**: webpack/rspack(수백 개, 과도) vs Rollup/Rolldown(~50개, 합리적) vs esbuild(~30개, 너무 적음)
- **이유**: webpack처럼 모든 걸 옵션으로 열면 유지보수 지옥. esbuild처럼 너무 적으면 유연성 부족. Rollup 수준이 실무 균형점.

**MVP (B1) 옵션**:
- `entry`, `output.dir`, `output.format` (esm/cjs/iife), `output.entryFileNames`
- `external`, `platform` (browser/node/neutral), `target` (es2020 등)
- `minify`, `sourcemap` (true/false/inline/hidden), `define`, `drop`

**B2 옵션**:
- `resolve.alias`, `resolve.extensions`, `resolve.conditionNames`, `resolve.mainFields`, `resolve.preserveSymlinks`
- `output.chunkFileNames`, `output.assetFileNames`, `output.banner`/`footer`
- `treeshake`, `treeshake.moduleSideEffects`, `jsx`, `tsconfig`

**B3 옵션**:
- `plugins`, `output.globals`, `output.intro`/`outro`
- `css.modules`, `css.minify`, `server.port`/`host`/`hmr`
- `worker`, `experimental.reactRefresh`

**안 할 것**: webpack `module.rules` (D073 ParserAndGenerator로 대체), `optimization.splitChunks` (자동 code splitting), `resolve.fallback` (플러그인으로), `externalsType` (후순위), `stats` (기본 출력 충분)

**플러그인 디스패치 방식**:
- **결정**: 함수 포인터 구조체 + Rolldown pre-sort (방식 E)
- **비교**: 문자열 라우팅(A, Rollup) vs trait vtable(B, Rolldown) vs 매크로 코드 생성(C, rspack) vs enum+comptime(D, Zig 전용) vs 함수 포인터 구조체(E)
- **이유**: Zig에서 가장 자연스러움. optional 함수 포인터로 미구현 훅은 null → O(1) 스킵. Rolldown처럼 초기화 시 훅별 플러그인 순서 미리 계산 → 매 호출 정렬 없음.
- **배제 이유**:
  - A (문자열): 런타임 문자열 비교, 오타 컴파일 타임에 못 잡음
  - B (trait): Zig에 trait 없음. 인터페이스로 대체 시 20개+ 메서드가 장황
  - C (매크로): Zig에 proc macro 없음
  - D (enum+comptime): `@field(plugin, @tagName(kind))`는 읽기 어렵고 디버깅 불편
- **설계**:
  ```
  Plugin = struct {
      name: []const u8,
      resolve_id: ?*const fn(*Context, ResolveIdArgs) Error!?ResolveResult = null,
      load: ?*const fn(*Context, LoadArgs) Error!?LoadResult = null,
      transform: ?*const fn(*Context, TransformArgs) Error!?TransformResult = null,
  }

  PluginDriver = struct {
      plugins: []const *const Plugin,
      resolve_order: []const usize,   // pre-sorted (Rolldown 패턴)
      load_order: []const usize,
      transform_order: []const usize,

      fn resolveId(self, ctx, args) !?ResolveResult {
          for (self.resolve_order) |idx| {
              if (self.plugins[idx].resolve_id) |hook| {
                  if (try hook(ctx, args)) |result| return result;  // bail
              }
          }
          return null;
      }
  }
  ```
  - MVP: PluginDriver 구조체만 두고 plugins 비어 있음. 플러그인 없으면 기본 동작
  - 새 훅 추가: Plugin 필드 1줄 + PluginDriver dispatch 함수 1개
- **참고**: `references/rolldown/crates/rolldown_plugin/src/plugin_driver/build_hooks.rs` (pre-sort), `references/rspack/crates/rspack_hook/` (실행 전략)

**처음부터 설계에 포함해야 하는 B3 항목**:
- **PluginDriver 구조체**: 위 설계대로 처음부터 배치. 플러그인이 없으면 모든 훅이 null → 오버헤드 0.

**나중에 끼워넣어도 되는 B3 항목** (아키텍처 변경 없음):
- `plugins` 실제 구현 (PluginDriver에 플러그인 등록 + N-API 바인딩)
- `output.globals`: emitter에서 external → 글로벌 변수 치환. IIFE 포맷 구현 시점에 추가
- `output.intro/outro`: codegen 앞뒤 문자열 추가 (1줄 변경)
- `css.*`: Lightning CSS C ABI 호출 (독립적)
- `server.*`: 번들러 위 레이어
- `worker`: code splitting 위에 올림
- `experimental.reactRefresh`: transformer visitor 추가 (독립적)

### D081: Resolver 코드 구조
- **결정**: Rolldown 3계층 (A 방식)
- **비교**: 3계층(A, Rolldown/oxc — resolver + cache + plugin) vs 단일 파일(B, esbuild/Bun — 한 파일에 전부) vs 기능별 분리(C, webpack — 5개+ 파일)
- **이유**: ZNTC 코드베이스가 이미 모듈별 분리 패턴. Zig에서 파일=모듈이라 분리가 자연스러움. 각 계층이 독립 테스트 가능.
- **배제 이유**:
  - 단일 파일 (esbuild): Go는 패키지 내 큰 파일이 문화적으로 허용되지만, Zig에서는 파일 분리가 관용구. 3000줄 단일 파일은 가독성 나쁨
  - 기능별 5개+ (webpack): package.json exports 복잡도를 아직 모르는 상태에서 미리 나누면 오버엔지니어링
- **설계**:
  ```
  src/bundler/
    resolver.zig        — 순수 경로 해석 (node_modules, package.json exports, 확장자)
    resolve_cache.zig   — import kind별 조건 세트 관리 + 결과 캐시 (D064)
    (B3) PluginDriver를 통해 resolve 훅 확장
  ```
- **참고**: `references/rolldown/crates/rolldown_resolver/`, `references/rolldown/crates/rolldown_plugin_vite_resolve/`

### D082: Per-Node 플래그 저장 전략 (@__PURE__ 등)
- **결정**: extra_data 슬롯 확장 (기존 패턴 재사용)
- **배경**: tree-shaking에서 `@__PURE__`, `@__NO_SIDE_EFFECTS__` 등 per-node 플래그가 필요. 24B 고정 노드(D037) 안에 공간 없음.
- **비교**:
  - flags 비트 빌리기: call_expression의 u16 flags에서 1비트씩 사용. 단순하지만 arg_count 범위 축소 (32767→16383). 플래그 추가마다 범위 계속 축소.
  - node_flags 사이드 테이블 ([]u8/u16/u32): 노드당 별도 플래그 배열. 모든 노드에 +N 바이트 낭비 (리터럴/식별자 등 플래그 불필요한 노드 포함). 새로운 패턴 도입 필요.
  - **extra_data 슬롯 확장**: call_expression을 data.binary → data.extra로 변경. extra_data에 [callee, args_start, args_len, flags] 저장. flags가 u32이므로 32개 플래그 가능, 슬롯 추가하면 무제한.
  - 노드 크기 확장 (24B→32B): 캐시 효율 33% 감소, WASM 직접 접근 포맷 변경. 모든 노드에 영향.
  - 가변 크기 노드 (Bun/esbuild 방식): 프로젝트 전체 재작성. WASM 직접 접근(D037 차별점) 포기.
- **이유**: extra_data는 이미 function/class 등 복잡한 노드가 사용하는 검증된 패턴. 필요한 노드만 필요한 만큼 슬롯 추가 (메모리 효율). 새 배열 불필요. WASM 호환 유지 (extra_data 배열 하나로 통합). call_expression도 이미 args를 extra_data를 통해 접근하므로 성능 영향 미미.
- **배제 이유**:
  - flags 비트: 플래그 추가될 때마다 arg_count 범위 축소. 다른 번들러(esbuild/oxc/Bun)는 인자 수 제한 없음 — ZNTC만 제한 생기는 건 비대칭
  - node_flags 배열: 10만 노드 × 4B = 400KB 추가인데, 대부분의 노드는 플래그 불필요. 메모리 낭비
  - 노드 크기 확장: 모든 AST 순회 성능에 영향. 캐시 라인당 노드 수 감소 (2.6 → 2개)
  - 가변 크기: WASM 직접 접근 포기 + 프로젝트 전체 재작성 비용
- **참고**: esbuild(`ECall.CanBeUnwrappedIfUnused: bool`), oxc(`CallExpression.pure: bool`), Bun(`E.Call.can_be_unwrapped_if_unused: CallUnwrap(u2)`) — 모두 가변 크기 노드라 필드 추가로 해결. ZNTC는 24B 고정이므로 extra_data로 동등한 확장성 확보.
- **전환 완료 노드**: call_expression, new_expression, static_member_expression, computed_member_expression, private_field_expression, unary_expression, update_expression, arrow_function_expression, tagged_template_expression
- **inline 유지 노드**: identifier_reference, string_literal (분석 단계 플래그만 필요 → tree-shaker 자체 구조에서 관리), array/object_expression (포맷팅 힌트는 span에서 유추), binary/assignment_expression (연산자 종류만, 확장 불필요)
- **규칙**: "파싱 시 설정되는 플래그가 있는 노드 → extra_data. 분석 시 플래그만 필요한 노드 → 해당 분석 단계의 자체 구조. 플래그 불필요/유추 가능 → inline 유지"

### D090: CJS→ESM Interop — Rolldown 방식 (2026-03-27)
- **결정**: Rolldown의 `Interop` enum (`babel`/`node`) + `ModuleDefFormat` enum 도입
- **이유**: esbuild의 암묵적 인자(isNodeMode 유무)보다 타입으로 의도 표현이 유지보수에 유리. ZNTC가 하드코딩 `1`로 버그가 발생했던 사례.
- **설계**: importer의 def_format(확장자/package.json)으로 interop 모드 결정. ESM importer → Node 모드, 기타 → Babel 모드.
- **참고**: Rolldown `normal_module.rs:interop()`, esbuild는 `isNodeMode` 인자 생략으로 Babel 모드
- **외부 패키지에도 같은 규칙** (2026-12-26): `--format=cjs` 출력의 `require("외부 패키지")`에서 default를 읽을 때도 importer가 모드를 정한다. Babel 모드에서는 `__esModule`이 있는 패키지의 default가 `exports.default`다. 전에는 언제나 `module.exports`여서 `import styled from 'styled-components'`가 객체 전체였다. Node 내장 모듈에는 `__esModule`이 없으므로 `require`를 그대로 쓴다. `export { default } from`, `export * as ns from`, 여러 파일을 거친 import도 같다.
- **모드는 언제나 import 문을 쓴 파일이 정한다** (2026-12-27): 다른 청크가 읽는 default, `import()`, 다른 파일이 넘겨주는 default와 이름공간도 같다. 전에는 한 CommonJS 파일을 읽는 모두가 목록의 첫 importer 의 답을 받았고, 그 목록의 순서는 파일을 읽은 스레드에 달려 있었다. importer 들의 방식이 같으면 CommonJS 파일의 청크가 값 하나를 내보낸다. 다르면 `require_x` 를 내보내고 저마다 읽는다. `import()` 로 여는 청크는 Node 방식의 이름공간을 내보내고, 다른 방식의 파일이 그것을 바꾼다. 이름(`exports.x`)은 방식과 상관없으므로 늘 값으로 나간다. 보존된 파일(`preserveModules`)의 `import()` 는 Node 가 여는 것이므로 언제나 Node 방식이다.
- **외부 이름은 쓸 때마다 모듈에서 읽는다** (2026-12-26): CommonJS 출력에서 `import { x } from "pkg"`는 `import_Pkg.x`로, default는 `value.default`로 적는다. 변수에 한 번 복사하면 나중에 바뀐 값이 보이지 않는다. 함수 호출은 `(0, import_Pkg.x)()`로 적어 모듈이 `this`로 넘어가지 않게 한다. 라이브러리 34개를 minify 해서 재면 복사하던 때보다 0.9% 작다(gzip도 같다).
- **default만 있는 파일의 모양은 번들과 다르다** (2026-12-26): 번들은 `module.exports = value`로, 파일 하나는 `exports.default = value`에 `__esModule`을 붙여 쓴다. 번들은 그 자체가 패키지라서 `require("pkg")`가 바로 값을 주어야 하고, Rollup과 Rolldown도 그렇게 쓴다. 파일 하나는 다른 도구가 바꾼 파일들이 `require("./file").default`로 읽고, esbuild·Babel·TypeScript가 모두 그렇게 쓴다. `outputExports`를 직접 쓰면 두 출력이 같다.
- **파일 하나의 CommonJS 출력에도 같은 규칙** (2026-12-26): 이 경우 importer의 종류는 확장자로만 정한다(`.mjs`·`.mts`면 Node 모드). `tsconfig.json`의 `"esModuleInterop": false`는 이 출력에서만 쓰고, 그러면 default를 언제나 `exports.default`로 읽는다. 번들러를 거치지 않는 이유: 번들러를 넣으면 트랜스파일 전용 WASM이 4MB에서 8MB로 커지고, 필요한 것은 심볼을 `import_Pkg.name`으로 적는 표뿐이다(`src/transpile/commonjs.zig`).

### D091: 번들러 .js 파싱 — Unambiguous 모드 (2026-03-27)
- **결정**: 번들러에서 .js/.jsx를 Unambiguous 모드로 파싱 (oxc 방식). .ts/.tsx는 확정 module.
- **이유**: .js 파일이 import/export 없이도 번들에 포함될 수 있으므로, script/module 자동 판별 필요.
- **설계**: `configureForBundler()` API 분리. .ts/.tsx는 `is_unambiguous=false` (확정 module), .js/.jsx는 `is_unambiguous=true` (자동 판별).
- **참고**: oxc `ModuleKind::Unambiguous`, esbuild는 package.json "type" 기반

### D092: export * default 제외 — ESM 스펙 준수 (2026-03-27)
- **결정**: `collectExportsRecursive`에서 `export *` 재귀 전에 seen에 "default" 추가
- **이유**: ECMAScript 15.2.3.5 — `export *`는 `default`를 제외해야 함. date-fns에서 불필요한 default 추가 발견.
- **참고**: esbuild, rolldown 모두 동일하게 default 제외

### D093: Tree-shaker 2단계 — export 수준 DCE (2026-03-27)
- **결정**: purity.zig 공유 모듈로 expression 순수성 분석 확장 + export_default_declaration 순수성 검사
- **이유**: tslib `export default { ... }` 패턴에서 33개 함수가 모두 살아남음 (15.9KB vs esbuild 847B)
- **설계**: object/array/conditional/binary/unary/member expression 순수성 판정. 재귀 깊이 128 제한.
- **결과**: tslib 15.9KB → 793B (95% 감소)

### D094: StmtInfo 기반 statement-level tree-shaking — rolldown 방식 (2026-03-27)
- **결정**: rolldown의 StmtInfo 방식 도입 — 심볼 인덱스 기반 도달성 분석
- **이유**: 기존 span 기반 이름 매칭은 linker rename 후 불일치 발생. import binding 추적 불가.
- **설계**: semantic analyzer의 `symbol_ids[node_index]` 재활용. import를 side-effect-free로 처리. emitter에서 `transformer.new_symbol_ids`로 new_ast 기반 StmtInfo 구축.
- **결과**: pathe 13.8KB → 3.2KB (ESM), fp-ts 11.3KB → 5.0KB, smoke ❌ 4→2개
- **참고**: rolldown `StmtInfo` + `declared_stmts_by_symbol`, esbuild `Part` 시스템

### D095: exports 조건 해석 Node.js 스펙 준수 (2026-03-27)
- **결정**: `resolveConditions`에서 exports 객체의 key 순서로 탐색 (이전: conditions 배열 순서)
- **이유**: tslib `import.node` → CJS wrapper로 오매칭. Node.js 스펙은 exports key 순서가 우선.
- **결과**: tslib --platform=node 22KB FAIL → 1KB OK
- **참고**: esbuild는 conditions를 set으로 처리 + exports key 순서 순회

### D096: 번들러 병렬화 개선 + tree-shaker 역인덱스 (2026-03-29)
- **결정**: (1) finalize를 parseModule에 통합 — parse_arena 소유로 스레드 안전 (2) stmt_info O(S×N)→O(N log S) 단일 패스 (3) sym→stmt 역인덱스로 enqueue/isImportLive O(1) 조회
- **이유**: 프로파일링 결과 two bottlenecks — lodash-es 641모듈에서 finalize+resolve 순차 실행 81%, three.js에서 tree-shaker 89% (O(S×N) + O(S²))
- **결과**: three.js 1095ms→233ms (4.7배), lodash-es 210ms→159ms (1.3배), smoke 125개 전체 통과
- **보류**: resolve 병렬화 (95ms, 모듈당 0.15ms) — Zig 0.16 async/await 지원 후 rolldown 방식(join_all) 또는 esbuild 방식(파일 단위 파이프라인) 비교하여 결정. 현재는 절대값이 작아 투자 대비 효과 낮음.
- **참고**: esbuild — goroutine+channel 파일 단위 파이프라인, rolldown — tokio::spawn+join_all import 단위 병렬

### D097: 플러그인 state를 PluginState 구조체로 분리 (2026-04-13)
- **결정**: Transformer core에 산재하던 plugin-specific runtime state를 `plugin_state.zig`의 `PluginState` 구조체로 이사. 각 플러그인은 sub-struct(`plugins.worklet`, `plugins.refresh`) 소유.
- **이유**: 기존 Transformer에 `auto_worklet_next`, `worklet_body_depth`, `refresh_registrations` 등 7개+ 플러그인 필드 혼재 → core가 "generic JS transformer"가 아닌 "React+Reanimated 특화"로 변질. 유지보수 시 관심사 혼동.
- **설계 원칙 (유지보수 안전장치)**:
  1. **Plugin state 접근은 자기 plugin만**. Cross-plugin 직접 접근 금지 (예: `refresh.zig`가 `plugins.worklet.*`를 읽으면 안 됨).
  2. **Core는 명명된 hook point 함수로만 plugin 상태 접근** (예: `visitBodyWorkletAware`, `dispatchFunctionPlugins`).
- **왜 Visitor-Hook 아키텍처(Option B)로 가지 않았나**: Zig는 trait/interface가 없어 hook dispatch가 타입 안전성을 약화시킴. ZNTC는 내부 플러그인만 상정(써드파티 AST 플러그인 비목표)이라 hook 인프라는 과설계. 위 규칙을 지키면 추후 B로 전환 비용이 저렴 (state는 이미 plugin별로 뭉쳐있음 → dispatch만 간접화).
- **참고**: oxc의 `TransformCtx`도 동일 패턴 (내부 플러그인 state를 단일 ctx struct). oxlint만 외부 JS 플러그인을 별도 프로세스 경계로 분리.
- **관련**: #1195, PR #1196 (Phase 1a — worklet 이사), PR #1197 (Phase 1b — refresh 이사)
- **(해소됨, 2026-06-15)** 과거 `worklet_plugin.zig` 가 `plugins.refresh.suppress_registration` 을 직접 세팅하던 cross-plugin 위반은 더 이상 없다 — 현재 `suppress_registration` 의 writer 는 core 훅(`transformer/functions.zig`) 뿐이고 reader 는 refresh 플러그인 자신(`transformer/refresh.zig`)이다. `worklet_plugin.zig` 는 `plugins.worklet.*` 만 건드린다.

### D098: TranspileOptions 전달을 단일 JSON payload로 통일 (2026-04-14)
- **결정**: CLI/NAPI/WASM 공용 경계에서 옵션을 필드별 인자 → 단일 JSON 페이로드로 전환. `transpile.zig`의 `optionsFromJson()`이 유일한 파서.
- **이유**: 필드별 인자는 타겟(CLI/NAPI/WASM)마다 파싱/검증을 중복 구현 → 필드 추가 시 3곳에 흩어진 변경. 실제로 `TranspileResult`의 `es_target` / `source_root` 같은 신규 필드가 일부 타겟에만 연결되어 있던 버그(2c63d360 수정) 발생.
- **효과**: `zntc.config.json` 자동 로드(D099)도 동일 파서 재사용 → 옵션이 한 곳에 정의되면 모든 경로로 자동 전파. DTO ↔ TS `TranspileOptions` 필드 sync는 `src/config_options_dto_test.zig`로 자동 검증 (DTO 가 `TranspileOptionsDto` → `ConfigOptionsDto` 로 rename 되며 테스트 파일명도 변경됨 — 구 `transpile_options_dto_test.zig` 는 존재하지 않음).
- **관련 커밋**: 8047603a(migrate), 0d1efd43(DTO sync test)

### D099: `zntc.config.json` 자동 로드 + JSON Schema 자동 생성 (2026-04-14)
- **결정**:
  1. CLI가 cwd에서 `zntc.config.json`을 찾으면 자동 로드하여 기본값으로 적용. CLI 인자가 이 값을 덮어쓴다 — **우선순위: CLI > config.json**.
  2. `zig build schema` → `transpile-options.schema.json`을 comptime reflection으로 생성 (biome 방식).
  3. config 파일에 `"$schema": "./transpile-options.schema.json"` 선언으로 VSCode/IntelliJ autocomplete.
- **이유**: 옵션 정의를 Zig 코드(`TranspileOptions`) **한 곳**에만 두고 JSON schema / TS 타입 / CLI flag / config 로더가 모두 이를 따르도록 단일 소스 진실(single source of truth) 확립. 수동 schema 유지 부담 제거.
- **제약**: 번들러 전용 필드(`external`, `alias`, `entryPoints` 등)는 자동 로드 대상이 아님. `zntc.config.{ts,js,...}` 또는 CLI/JS API로 지정.
- **관련 커밋**: e9272ac1(schema gen), e8b8e9cf(config auto-load)

### D100: Rich Diagnostic 시스템 확장 (2026-04-14)
- **결정**: 단일 message + span 구조를 multi-span label + help hint + docs URL 구조로 확장.
- **구성**:
  - Primary span + 보조 `labels[]`: "previously declared here" (6개 재선언 에러), "referenced from" (3개 참조→정의 에러)
  - `help`: 수정 방향 hint
  - `docs_url`: `ZNTCxxxx` 에러 코드별 Starlight 문서 URL (`documents/` 사이트, 소문자 `zntc` 세그먼트 사용)
- **노출 경로**:
  - CLI: ANSI 컬러 코드 프레임 + exit 1
  - `@zntc/core` `transpile()`: `TranspileResult.errors`에 렌더된 문자열 (tsc 호환 — 에러 있어도 `code` 반환)
  - `@zntc/core` `build()`: `{ errors, warnings }` 구조화 배열 (`{ text, location }`)
- **이유**: 참조 관계가 있는 에러(재선언, undefined reference)는 single-span으로 "어디서 문제가 시작됐는지"를 보여줄 수 없음. rust/rolldown/Bun 모두 multi-span으로 전환. docs URL은 Starlight 사이트와 연결하여 CLI → 웹 연속성 확보.
- **관련 커밋**: 9dfea7dd, 9d9b3ab5, 75626350, 853ad5c2, fa257fed, 2698079e, abd1d11b(crash report)

### D101: `@zntc/plugin` subprocess 경로 제거 — NAPI 단일화 (2026-04-17)
- **결정**: JS 플러그인 실행 경로를 **NAPI (`@zntc/core`) 단일화**. 기존 subprocess IPC 기반 `@zntc/plugin` 패키지와 `src/bundler/subprocess_plugin.zig`, Zig CLI의 `--plugin` / `zntc.config.{ts,js}` 자동 로드 전부 제거.
- **이유**:
  1. `@zntc/core` NAPI(D의 3단계) 완성 이후 subprocess 경로는 **중복**. npm CLI(`packages/core/bin/zntc.mjs`)가 사실상 모든 사용자 진입점인데 내부적으로 이미 NAPI 호출.
  2. 매 모듈마다 JSON 왕복 IPC는 NAPI TSFN 대비 느림 + 디버깅 어려움.
  3. 유지보수 부담: 2곳(subprocess/NAPI)에 플러그인 호출 로직을 이중 관리.
- **업계 기준**: Rolldown/Rspack 모두 NAPI 단일화. esbuild만 subprocess인데, 이는 Go가 NAPI 생태계가 약해서 취한 선택. Zig는 NAPI 네이티브 지원(`vendor/node-api-headers/`) 있어 esbuild 제약 없음.
- **영향**:
  - Zig 독립 바이너리(`zig-out/bin/zntc`)는 JS 플러그인 미지원 (builtin만). 실사용자는 npm CLI를 쓰므로 영향 미미.
  - `packages/plugin/` (886줄), `src/bundler/subprocess_plugin.zig` (790줄), 통합 테스트 `plugin.test.ts`(700줄) + `config-options.test.ts`(246줄) 제거 — 총 ~2600줄 감소.
  - `zntc.config.json` (JSON-only) 자동 로드는 유지 (D099).

### D102: Import attributes `with { type }` — `text` / `bytes` / `json` / `css` 는 읽는 방식을 정한다 (2026-12-25, 2026-04-25 결정 변경)
- **현재 결정**: 번들에 들어가는 파일은 `type` 이 확장자와 `--loader` 를 이긴다. `css` 는 적용되지 않은 `CSSStyleSheet` 를 준다. 상대 `url()` 이나 `@import` 가 있으면 고칠 방법이 없어 오류다. 그 밖의 `type` 과 키는 예전처럼 읽지 않는다. 외부 모듈에 붙은 속성은 그대로 출력한다. 플러그인이 내용을 준 모듈은 플러그인이 정한 로더를 쓴다.
- **바꾼 이유**: `bytes` 는 문자열, `css` 는 정의되지 않은 변수가 됐는데 아무 경고가 없었다. `bytes` 와 `text` 는 표준 제안에 뜻이 정해져 있다.
- **예전 결정 (아래는 당시 기록)**: ES2024 `with { type }` 는 **pass-through 메타데이터** 로만 취급. 파싱 + AST 보존 + codegen 라운드트립까지 수행하되, **loader 선택은 오직 확장자 기반** (`ModuleType.fromExtension`). attrs 기반 loader override 는 도입하지 않음.
- **실측 비교 (2026-04-25)**:
  - **esbuild**: attrs = loader override 도구. `.txt` + `type: "json"` → JSON 로더 강제, 알 수 없는 type (`yaml` 등) → 명시적 에러.
  - **rolldown**: attrs = 스펙 준수용 pass-through. 확장자 우선, attrs 는 출력 라운드트립만. 검증 없음.
- **이유**:
  1. ZNTC 는 이미 확장자 기반 loader 선택으로 Node/Vite/rolldown 생태계와 호환. 추가 기능 없이도 실사용 시나리오 전부 커버.
  2. `.txt` 파일에 `with { type: "json" }` 쓰는 실사용 사례 희박. override 는 사내 convention 등 엣지 케이스용.
  3. 검증 엄격성은 런타임 (Node ESM) 책임. 번들러가 spec-policing 할 위치 아님.
  4. rolldown-vite 가 Vite 2 기반이라 ZNTC 가 rolldown 철학과 맞추는 게 사용자 혼란 적음.
- **라운드트립 완성 범위 (PR #1836, #1838)**:
  - static `import x from "./y" with { ... }`
  - dynamic `import("./y", { with: {...} })`
  - re-export `export { x } from "./y" with { ... }`
  - `export * from "./y" with { ... }` / `export * as ns from "./y" with { ... }`
  - `assert` → `with` 자동 마이그레이션 (static import 한정)
- **미구현으로 남긴 것**: attrs → loader override, 알 수 없는 type 검증, 확장자 mismatch diagnostic. **필요 발생 시 재검토** 하되 현 시점엔 Won't Fix.

### D103: Type-level function param name 보존 — esbuild/Bun strip-only 정책 부분 이탈 (2026-05-04)
- **결정**: TS / Flow 의 type-level function (`(name: T, ...) => Return`) 의 param name 을 AST 에 보존. `parseTypeMemberParam` (TS) / `parseFunctionTypeParamList` (Flow) 가 빈 노드 만들지 말고 `ts_property_signature` / `flow_property_signature` 의 `[key, type_ann, flags]` layout 을 정보로 채움. Flow 의 arrow type 노드도 `flow_literal_type` sentinel 대신 `flow_function_type` 으로 보존.
- **실측 비교 (2026-05-04)**:
  | Parser | Top-level type 노드 보존 | Type-level function param.name 보존 |
  | --- | --- | --- |
  | **oxc** | ✅ `TSFunctionType.params: FormalParameters` | ✅ |
  | **swc** | ✅ `TsFnType.params: Vec<TsFnParam>` | ✅ |
  | **@babel/parser** | ✅ | ✅ (`param.name`) |
  | **hermes-parser** | ✅ | ✅ (`param.name.name`) |
  | **esbuild** | ❌ `skipTypeScriptFnArgs` strip | ❌ |
  | **Bun** (esbuild fork) | ❌ `skipTypescriptFnArgs` strip | ❌ |
  | **ZNTC (이전)** | TS ✅ / Flow ❌ (`flow_literal_type` sentinel) | TS ❌ / Flow ❌ (둘 다 strip) |
  | **ZNTC (D103 후)** | TS ✅ / Flow ✅ | TS ✅ / Flow ✅ |
- **이유**:
  1. **Codegen plugin** (`@react-native/codegen` 등가) 의 `codegenNativeCommands<T>` 처리에 `T` interface 의 method param name 이 필요 (#2462). reference 가 `param.name.name` 직접 사용.
  2. **TS 측은 이미 부분 보존** (top-level type 노드는 모두 별도 tag 로 정보 보존, type member param 만 strip) — Flow 도 같은 모델로 가야 일관성. 본 결정 전엔 TS / Flow 가 비대칭.
  3. **성능 영향 측정 noise 안** — `Pipeline Profile` Parser 시간 변동 ±35% 가 측정 noise 자체 (Debug build 5-runs avg). Release 측정도 의미적 영향 없을 것으로 추정.
  4. **메모리**: type 노드가 strip-only sentinel (8B `data: .none = 0`) 대신 정보 extras (16-32B). type-heavy 코드에서 노드 메모리 ~2-4x — 다만 transformer strip 단계에서 통째 버려져 영구 유지 X.
- **trade-off (정직)**:
  - ZNTC 의 reference 인 Bun 이 strip-only 진영. ZNTC 가 부분 이탈해서 oxc/swc/babel/hermes 진영으로 일부 이동. 기존 `flow_literal_type` 정책 (multi-purpose strip sentinel) 의 다른 사용처 (conditional / indexed access / keyof / typeof / 리터럴) 는 그대로 — TS 도 일부 strip (`ts_indexed_access_type` 는 `addEmptyExtraNode`) 하니 정책 일관성.
- **영향 범위**:
  - `parseTypeMemberParam` 9 callers (TS interface method, function type, mapped type 등) — 빈 ts_property_signature 가정 안 하던 caller 라 변경 영향 0 (자동 동작).
  - `parseFunctionTypeParamList` 호출자 (Flow function type 4 path) — 동일.
- **codegen plugin (#2462) 효과**: `extractCommandParams` 의 source-text 기반 depth-aware paren split fallback 제거 가능 → AST 기반으로 단순화.

### D104: ResolveCache + ResolvedModule owner discipline (2026-05-25)
- **결정**: `ResolvedModule` 의 모든 path-bearing variant 가 `owner: Owner { owned, borrowed }` discriminator 보유 — default 없음, caller 명시 강제. `PathRef` 3-variant (`.interned`/`.specifier`/`.owned`) 로 slice lifetime 을 type system 으로 표명. `internResolvedModule` 가 모든 plugin 결과 path 를 `path_pool` (mime) / `dataurl_arena` (data) 로 cache-owned slice 변환 — 반환값은 항상 caller borrow only.
- **이유**:
  1. **silent leak / panic 차단**: bool 또는 default 가 있으면 caller 가 owner 명시 누락 시 silent leak (free 안 함) 또는 panic (static literal free). enum + no-default 로 compile-time 강제.
  2. **NAPI plugin path leak 해소**: `internResolvedModule` 의 `.virtual` 등 pass-through 가 plugin alloc 한 path 를 free 하지 않아 매 build 마다 leak. owner discriminator + intern 으로 일관 해소.
  3. **OOM rollback 안전성**: `putModule` 의 partial-clone rollback 이 shared backing 의 `.owned` slice 를 double-free 하던 버그를 `rollbackOomCloned` 의 `.specifier=""` sanitize 로 차단. 모든 path-bearing variant 에 OOM injection 회귀 가드 추가.
  4. **PathInternPool 16-shard**: resolve hot path 의 mutex 경합 해소 — 5051 module monorepo 에서 resolve 단계 -31% (969→671ms). `cache_shards` 와 동일 N, hash low-bit mask 로 shard 선택.
  5. **Watch mode RSS bound**: `IncrementalBundler` 가 N-rebuild 마다 ResolveCache 재생성 — `path_pool.arena` / `dataurl_arena` 의 monotonic growth 차단.
- **trade-off**:
  - default 없음 = caller 추가 명시 부담 (모든 ResolvedModule literal 에 `.owner = .owned/.borrowed`). 비용보다 안전성 이득 큼 (silent UB > verbose 명시).
  - `dataurl_arena` 가 dedup 없음 (base64 큰 데이터 hash 매칭 거의 없음) — IncrementalBundler reset 으로 bound 보장.
  - 모든 mutex (cache_shard / path_pool shard / dataurl_arena / browser_cache) 의 lock order 명시 (deadlock 방지).
- **영향 범위** (파일/라인은 2026-06-15 기준으로 현행화):
  - `internResolvedModule` (`resolve_cache.zig`, 현재 `pub fn internResolvedModule` ~900행) — 모든 variant 분기 추가
  - NAPI bridge `pluginResolveId` (packages/core/src/napi/plugin_bridge.zig) — `buildOwnedFile/Virtual/Disabled` 헬퍼로 dupe+owner atomic 보장
  - `runtime_helper_modules.resolveIdHook` — borrow specifier → `.owner = .borrowed`
  - `clonePathRefIfNeeded` (module_store.zig) — `.interned` 만 store-owned 로 clone (others pass-through)
  - `bundler/domain/graph/resolve_imports.zig` (구 `bundler/resolve_imports.zig` 에서 이동) ~222/449행 `unreachable` → `std.debug.panic` (release UB → meaningful diagnostic)

### D105: 웹 CLI lazy 컴파일 = 접근 1(JS dev 서버 + 네이티브 프리미티브) (2026-05-31)
- **결정**: 웹 CLI(`zntc dev`)의 lazy on-demand 컴파일은 **JS dev 서버(zntc.mjs)가 정본**으로 남고, lazy 의 어려운 로직(parse 지연·shared-off+export-all 결정론·경로해시 네이밍·IIFE registry)은 **네이티브(번들러)에 단일 진실**로 두며, **NAPI `build`/`watch` API 로 프리미티브를 노출**해 JS 가 그 위에 **얇게**(seed맵+청크캐시+라우트) 오케스트레이션한다. Zig DevServer(`startDevServer`)는 RN/임베더/no-JS 경로로 유지(웹 정본 아님). 접근 2(웹 CLI 를 네이티브 Zig 서버로 전환)는 **불채택**.
- **이유**:
  1. **포지션이 강제**: zntc 는 Vite/Rspack 형 **수평(남들이 위에 올라타는) 번들러** — 메타프레임워크/앱이 dev 라이프사이클에 JS 미들웨어·SSR·가상모듈·변환을 주입한다. 제품 표면 = **임베드 가능한 JS dev 서버**라 네이티브 서버로는 그 임베더빌리티를 못 준다. (zntc.config.ts 가 메인 설정인 건 vite.config 와 동형이고, Vite/Rollup 어댑터는 호환용.)
  2. **선례 = Rspack**: Rust 코어 + **JS dev 서버(@rspack/dev-server)** + JS 플러그인. `experiments.lazyCompilation` 도 JS 미들웨어가 Rust 에 컴파일 요청 → 우리 접근 1 과 동형. (네이티브 서버는 Bun/Turbopack 처럼 런타임/프레임워크를 **소유한 수직형**만 정당.)
  3. **이중화 최소화**: 컴파일 프리미티브·결정론은 번들러에 한 곳. dev 서버는 그 위 얇은 층뿐. 역참조(이름→seed)도 **네이티브가 `pathHash` 제공** → JS 가 Wyhash 재구현 안 함(drift 차단).
- **노출(PR-A)**: `build`/`watch` 옵션에 `lazyCompilation`(bool), `lazyForceParse`(string[]); 결과에 `lazySeeds: [{ pathHash, path }]`(`pathHash` = `truncate(u32, Wyhash(0,path))` 8-hex, entry 의 `__zntc_load_chunk("<stem>-<pathHash>.js")` 와 매칭). `restrictToChunk` 는 PR-B 로 유보(JS 가 build-all 후 `moduleIds` 로 청크 선택 가능).
- **후속**: PR-B(JS dev 서버 lazy 라우트+캐시), PR-C(watch/HMR 연동 + `--lazy`).

### D106: React Native 번들은 함수로 감싼다 (2026-12-26, 2026-04-06 결정 변경)
- **결정**: `--format` 이 없으면 React Native 번들 전체를 함수 하나로 감싼다(`iife`). 파일이 여러 개인 출력(`splitting`, `preserveModules`)은 그대로 `esm` 이다. 기본값은 `defaultFormat`(`src/bundler/application/build.zig`) 한 곳에서 정하고 CLI · Node.js API · WASM 이 같이 쓴다. 출력 파일의 확장자가 `.mjs` · `.cjs` 이면 그것이 먼저다.
- **이전 결정 (265ff68ba)**: "Metro 도 전역에서 실행하고, 우리 모듈은 `__esm` 이 격리한다"고 보고 감싸는 함수를 뺐다. 그때 고친 고장은 없었다. 전제 두 가지가 모두 틀렸다.
  1. Metro 의 번들은 전역에서 실행되지만, 모듈 하나하나가 함수(`__d(function …)`)다. 모듈의 변수는 전역이 되지 않는다.
  2. `__esm` 은 모듈의 **실행**만 미룬다. 변수는 다른 모듈이 읽을 수 있도록 함수 밖 최상위에 `var` 로 선언한다.
- **그래서 생긴 고장**: 클래식 스크립트의 최상위 `var` 는 전역 객체의 속성이다. 이름이 같은 전역이 있으면 덮어쓴다. React Native 는 `ErrorUtils.js` 에서 `global.ErrorUtils` 를 읽는데, 그 모듈을 `import ErrorUtils` 하는 쪽의 변수가 먼저 그 자리에 들어갔다. 앱은 첫 화면 전에 멈췄다(0.85 · 0.89, 개발 · 릴리스). `EventTarget` · `Event` 등을 다시 등록할 때 나오던 경고도 같은 원인이다.
- **이름을 바꾸는 것으로는 부족하다**: 전역 이름은 엔진 · React Native 버전 · 네이티브 모듈마다 다르고, 앱이 직접 만들기도 한다. 목록으로는 다 막을 수 없다.
- **한도**: Hermes 는 한 함수에서 클로저가 쓰는 변수가 65,536개를 넘으면 컴파일하지 않는다(`Error encoding bytecode`, 확인한 모든 버전). 최상위에는 이 한도가 없었다. 개발 번들은 모듈 7,000개 안팎에서 닿으므로, 그 뒤 모듈의 변수는 바깥쪽에 함수를 하나씩 더 두고 거기에 선언한다(`src/bundler/domain/emission/outer_scopes.zig`). 작은 번들의 출력은 함수 하나다.
- **크기와 속도** (RN 예제 앱, 릴리스, 감싸기 전 → 후): 소스맵을 만들 때의 바이트코드는 0.85 · 0.89 에서 4%, 0.79 · 0.83 에서 12% 작다. 압축(`minify`)한 번들은 각각 0.4%, 8% 작고, 읽어들이는 데 드는 명령 수는 9~11% 적다. 대신 `hermesc` 가 더 오래 걸린다(0.85 에서 CPU 1.9초 → 2.9초). JavaScript 는 33~42KB 크다.
- **개발 번들에서는 모듈마다 함수가 따로 있다**: Hermes 는 큰 소스를 함수마다 처음 부를 때 컴파일하고, 그때마다 바깥에 **보이는 변수를 모두** 다시 읽는다. 모든 모듈의 변수가 한 함수에 있으면 함수 수 × 변수 수만큼 걸린다. 변수를 바깥 함수 여러 개로 나누는 것은 도움이 되지 않는다(함수마다 1,000 · 4,000 · 16,000 · 50,000개로 재 봤다). 보이는 수가 같기 때문이다. 그래서 개발 번들의 모듈은 자기 변수를 자기 함수에 두고, 쓰는 exports 객체만 번호로 받는다(`__zntc_make_hot.scope`, D114). 첫 화면까지의 CPU 시간(Mac): 예제 앱은 0.79 에서 2.1초 → 0.4초, 0.85 에서 0.64초 → 0.38초, 0.89 에서 0.70초 → 0.32초. 큰 예제 앱은 0.79 에서 16초 → 1.3초, 0.85 에서 4.8초 → 1.4초. 번들은 3~5% 크다.
- **지키는 테스트**: `tests/integration/tests/react-native-globals.test.ts` 는 번들을 실행한 뒤 전역 객체가 그대로인지 본다. **감싸는 함수를 다시 빼려면** 이 테스트가 통과하는 다른 격리 방법이 먼저 있어야 한다.
- **바뀌는 것**: 번들의 최상위 변수를 전역으로 읽던 코드는 더 이상 읽지 못한다. 필요하면 `globalThis.name = …` 으로 직접 올린다. 진입 파일의 `export` 는 출력에 남지 않는다. 다른 번들러가 읽을 라이브러리를 만들 때는 `format: 'esm'` 을 적는다. ES 모듈은 이제 명세대로 strict 로 실행된다(전에는 `esm` 출력을 스크립트로 실행해서 아니었다).

### D107: 기본 포맷은 esm 이다 (2026-12-26, 소유자 결정)
- **결정**: `format`을 쓰지 않으면 출력 파일의 확장자를 따르고(`.mjs`는 `esm`, `.cjs`는 `cjs`), 그 밖에는 `esm`이다. 파일이 하나인 React Native 번들만 `iife`다. 네이티브 CLI · npm CLI · JavaScript API · WASM 이 모두 같고, 플랫폼(browser · node · neutral)과 파일 수도 가리지 않는다. 규칙은 `defaultFormat`(`src/bundler/application/build.zig`) 한 곳에만 있다.
- **이전**: 네이티브 CLI 만 브라우저 번들을 `iife` 로 냈다. npm CLI · API · WASM 은 `esm` 이었다. 같은 명령이 설치 방법에 따라 다른 파일을 만들었고, 문서도 둘로 갈렸다.
- **비교**: Rolldown 과 Bun 은 언제나 `esm` 이다. esbuild 는 브라우저면 `iife`, Node 면 `cjs`, neutral 이면 `esm` 이다.
- **이유**: 플랫폼이나 파일 수에 따라 포맷이 바뀌지 않아야 결과를 예측할 수 있다. 라이브러리의 `export` 가 말없이 사라지지 않는다. Node 에서는 최상위 `await` 가 되고, `"type": "module"` 패키지에서도 그대로 실행된다.
- **React Native 는 왜 다른가**: 번들을 클래식 스크립트로만 실행한다. `esm` 이면 최상위 변수가 전역이 되어 앱이 멈춘다(D106).
- **확장자가 먼저인 이유**: Node 는 `.mjs` 와 `.cjs` 를 package.json 과 상관없이 한 가지로만 읽는다. `-o out.cjs` 에 `import` 문을 쓰면 실행할 수 없는 파일이 된다. `--format` 을 직접 쓰면 그대로 따르고, 확장자와 어긋나면 경고한다.
- **`globalName` · `globals`**: 포맷을 정하지 않는다. `iife` 와 `umd` 중 어느 쪽인지 알 수 없고, 다른 옵션이 포맷을 바꾸면 위의 규칙이 한 문장으로 끝나지 않는다. 포맷 없이 쓰면 효과가 없다고 경고한다. 포맷을 직접 쓴 경우에는 경고하지 않는다. 여러 포맷을 한 설정으로 낼 때 `esm` 출력에도 같은 옵션이 들어가기 때문이다. esbuild 와 Rolldown 은 두 경우 모두 말없이 무시한다.
- **바뀌는 것**: 네이티브 CLI 로 만든 브라우저 번들은 `<script type="module">` 로 불러와야 한다. 예전처럼 쓰려면 `--format=iife` 를 적는다. 이전 동작을 위한 옵션은 두지 않는다.

### D108: `zntc build` 는 페이지가 불러오는 스크립트와 시트의 이름에 모두 해시를 넣는다 (2026-12-26, 소유자 결정)
- **결정**: 코드 분할 여부와 관계없이 `main-1a2b3c4d.js`, `main-1a2b3c4d.css`. HTML 이 직접 거는 시트도 같다(`src/main-1a2b3c4d.css`). 해시는 실제로 쓰는 내용으로 만든다(D072 와 같은 규칙: 이름이 같으면 내용이 같다). 분할하지 않으면 스크립트가 하나뿐이라 첫 진입점의 이름을 쓴다.
- **이유**: 전에는 시트가 `main.css`, 분할하지 않은 스크립트가 `bundle.js` 였다. 배포한 뒤 캐시에 남은 옛 시트가 새 스크립트를 만날 수 있었다. 이름이 겹치는 문제도 있었다. 페이지가 `src/main.css` 를 걸고 `main.js` 가 다른 시트를 import 하면, 둘 다 `main.css` 로 보여서 import 한 시트가 페이지에서 빠졌다.
- **다른 도구**: Vite, Rsbuild 는 스크립트와 시트에 모두 해시를 넣는다. Parcel 과 Bun(HTML 진입점)도 같다. webpack, Rspack 은 설정하지 않으면 넣지 않는다.
- **시트만 바뀔 때**: 그 시트의 이름만 바뀐다. 지연 페이지의 시트가 바뀌면 그 페이지를 `import()` 하는 스크립트도 이름이 바뀐다. 거기에 시트의 이름이 들어 있기 때문이다.
- **옛 이름으로 돌아가는 옵션은 두지 않는다**: 사용자가 적고 정식 출시 전이다.
- **그대로인 것**: `zntc dev`(HMR 이 시트를 이름으로 찾는다), `zntc bundle`, JS API, `public/`.

### D109: 쓰지 않는 문장에서 무엇을 해롭지 않다고 볼 것인가 (2026-12-26)
- **결정**: 쓰지 않는 코드의 **오류**는 보존하지 않고, 쓰지 않는 코드가 부르는 **호출**은 보존한다. 기준은 `purity.zig` 의 `isExprPure` 한 곳이다.
- **해롭지 않다** (아무도 값을 쓰지 않으면 지운다): 이름 읽기, `extends Name`, 멤버 읽기(`x.y`, `extends a.b`, 객체 spread. 객체와 key 가 해롭지 않을 때), 인자가 해롭지 않은 `@__PURE__` 호출, `as` 같은 타입 표기 안의 같은 것들.
- **함수만 반환하는 호출**은 인자가 모두 해롭지 않으면 사용하지 않는 ESM 최상위 변수의 초기화에서 지울 수 있다. 기본값이나 구조 분해가 없는 매개변수와 함수 하나만 돌려주는 본문을 확인한다. 재할당이나 동적 이름 조회가 없는 선언을 사용하며, `const` 는 같은 파일의 앞 문장에서 초기화한 경우만 허용한다. 다른 파일에 선언한 함수의 판정은 매 빌드마다 링크된 심볼로 다시 확인한다. `unused-closure-factories.test.ts` 에서 부수 효과와 대입을 함께 검사한다.
- **해로울 수 있다** (남긴다): 위 조건에 해당하지 않고 표시가 없는 호출(`make().x` 도 `make()` 를 부른다), `extends mixin(Base)`, 표시한 호출의 인자 안에 있는 호출, iterator 를 돌리는 배열 spread, 태그 템플릿, `static` 블록과 해로울 수 있는 `static` 필드 · computed key, 데코레이터, 리터럴에 적힌 getter 를 읽는 것.
- **일부러 잃는 것**: 없는 이름이나 아직 초기화되지 않은 이름을 읽을 때의 `ReferenceError`, 클래스가 아닌 것을 `extends` 할 때의 `TypeError`, 모르는 객체의 getter. 모두 결과를 쓰지 않을 때만이다. 멤버 읽기는 esbuild · Rolldown · Rspack 도 남기지만, 우리는 지운다. 앞의 둘은 셋도 지운다.
- **이유**: 2026-11-02 부터 `extends Name` 을 같은 파일의 앞에 있는 클래스일 때만 지웠다. 쓰지 않는 클래스 하나가 부모와 그 메서드가 쓰는 모든 것을 끌어왔다. `three` 의 `Vector3` 하나가 60 kB 에서 190 kB 가 되었다. 반대로 `make().x` 는 읽기로만 보고 호출까지 지워서 출력이 틀렸다.
- **더 엄격하게 바꾸지 말 것**: 크기를 먼저 잰다(`scripts/compare-packages.mjs --kinds named --bundlers …`). 이미 실행되기로 정해진 코드를 지우는 패스는 원래 더 엄격한 `isRemovableAtStmtPos` 를 쓴다.
- **지키는 테스트**: `tests/integration/tests/unused-expressions.test.ts` 가 각 표현식을 Node 와 번들에서 실행해 비교한다.

### D110: 지연 페이지의 CSS 는 `import()` 하는 쪽이 불러오고 기다린다 (2026-12-26)
- **결정**: 코드 분할한 ESM 출력에서 `import('./page')` 를 `import("./page.js").then(__zntc_css([시트…], import.meta.url))` 로 쓴다. 목록은 대상 청크를 실행하는 데 필요한 시트를 실행 순서대로 담고, 부르는 청크가 이미 가진 것은 뺀다. 인자는 `import()` 와 함께 계산되므로 스크립트와 시트를 동시에 받는다. `zntc build` 의 HTML 은 진입점이 정적으로 쓰는 시트만 건다. 그래서 앱의 진입 파일에는 시트를 부르는 코드가 없고, 진입 시트가 바뀌어도 스크립트의 이름은 그대로다.
- **이유**: 전에는 HTML 이 모든 시트를 걸고, 청크도 실행될 때 자기 시트를 한 번 더 넣었다. 그래서 첫 화면이 열지도 않은 페이지의 시트를 기다렸고, 쓰는 시트는 두 번 받았고, 두 번째 것이 맨 뒤에 붙어 규칙 순서가 바뀌었다. HTML 의 링크만 지우면 시트보다 페이지가 먼저 보인다.
- **순서**: 없는 시트는 목록에서 그다음에 오는, 이미 문서에 있는 시트 앞에 넣는다. 맨 뒤에 붙이면 공용 시트 둘을 쓰는 페이지가 어느 페이지를 먼저 열었는지에 따라 달라진다(Vite 와 Parcel 3 가 그렇다).
- **기각한 방법**:
  - *시트가 실패하면 `import()` 도 실패*: Vite·webpack·Rspack 의 방식이다. 시트 하나가 없다고 페이지 전체가 뜨지 않게 된다. 실패는 브라우저가 네트워크 오류로 알리고, 실패한 링크는 치워서 다음 `import()` 가 다시 받는다.
  - *공용 시트를 페이지마다 복사*: webpack·Rspack 이 기본 설정에서 작은 공용 시트를 이렇게 다루고, 그때는 순서가 언제나 맞는다. 대신 같은 규칙을 페이지마다 다시 받는다. 지금 방식에서 남는 차이는 두 페이지가 충돌하는 공용 시트 둘을 서로 반대 순서로 import 할 때뿐이다.
- **범위**: ESM 출력만. IIFE/UMD/AMD 는 청크가 자기 시트를 넣는 예전 방식 그대로다. CSP nonce 는 스크립트와 같은 `globalThis.__zntc_nonce` 를 쓴다.

### D111: `--preserve-modules` 는 원본의 폴더 구조를 지킨다 (2026-12-26, 프로젝트 소유자 결정)
- **결정**: `--preserve-modules-root` 가 없으면 출력에 들어간 모든 파일이 함께 속한 가장 안쪽 폴더에서 이름을 시작한다. root 가 있으면 그 아래 파일은 root 에서, 밖의 파일은 역시 공통 폴더에서 시작한다 (`node_modules/dep/index.js`).
- **이전**: root 가 없거나 root 밖이면 파일 이름만 썼다. `button/index.js` 와 `input/index.js` 가 둘 다 `index.js` 가 되어 빌드가 `OutputPathCollision` 으로 멈췄다. 문서는 처음부터 `src/` 의 구조를 지킨다고 약속했다.
- **비교**: Rollup 과 Rolldown 도 같은 이름을 쓴다. 다른 점 하나: root 가 `src` 일 때 `src2/a.js` 는 두 도구에서 `2/a.js` 가 되지만, 여기서는 폴더 이름을 자르지 않고 `src2/a.js` 다.
- **대가**: 여러 폴더의 파일을 root 없이 빌드하던 사람은 출력 위치가 바뀐다 (`dist/x.js` → `dist/lib/x.js`). 모든 파일이 한 폴더에 있거나, root 아래에만 있는 빌드는 그대로다.
- **남은 충돌**: `a.js` 와 `a.ts` 처럼 확장자만 다르거나, root 아래의 파일과 밖의 파일이 같은 이름이 될 때다. 빌드가 오류 `ZNTC0207` 로 멈춘다.

### D112: 한 파일로 묶을 때 선언만 하는 모듈은 감싸지 않는다 (2026-12-26)
- **결정**: `import()` 로만 닿는 모듈도 함수 · 화살표 함수 · 상수만 선언하면 `__esm` 으로 감싸지 않고 번들의 최상위에 놓는다. 판정은 `src/bundler/domain/graph/plain_modules.zig` 한 곳에서 하고, 그런 모듈에는 `Module.plain` 표시가 붙는다.
- **이유**: `import()` 의 대상은 불러올 때까지 실행되면 안 되므로 감싼다. 하지만 선언만 하는 모듈은 실행할 것이 없다. `d3` · `lodash-es` · `date-fns` 는 모듈의 63~87% 가 그렇고, 모듈마다 감싸는 함수 · 시작하는 호출 · 변수 선언이 하나씩 더 들었다.
- **실행 순서**: 이 모듈이 import 하는 모듈은 이 모듈을 import 하는 쪽이 **그 자리에서** 시작한다. 그래서 `import './setup.js'` 가 먼저 실행되는 순서는 감쌀 때와 같다.
- **감싸는 경우**: `require()` 처럼 모듈 전체를 읽는 곳이 있는 모듈, 다시 내보내기(`export … from`) · `import * as` · `require()` · 외부 모듈이나 CommonJS 를 import 하는 모듈, `import()` 의 대상 자신, 계산이나 호출이 필요한 초기값. `import()` 로 닿는 모듈에 최상위 `await` 가 하나라도 있으면 모두 감싼다. 함수의 이름을 헬퍼로 붙이는 출력(ES5, `keepNames`)에서는 함수를 값으로 갖는 변수도 감싼다.
- **적용하지 않는 곳**: 개발 빌드 · `splitting` · `preserveModules` · React Native, 그리고 strict 가 아닌 CommonJS 파일이나 `--polyfill` 이 섞인 `iife` · `umd` · `amd` · `cjs` 출력. 감싼 모듈의 함수는 strict 로 실행되는데, 이런 출력의 최상위는 strict 가 아니어서 함수 안의 `this` 가 전역 객체로 바뀐다. React Native 앱은 해당하는 모듈이 1,031개 중 125개뿐이라 얻는 것이 적다.
- **크기** (`import()` 를 한 파일로, minify, 전 → 후 / 비교용 esbuild 0.28): `date-fns` 126,018 → 82,364 / 82,186, `lodash-es` 181,318 → 119,847 / 118,843, `rxjs` 101,395 → 77,571 / 73,523, `d3` 407,287 → 334,849 / 299,942. 앞 단계(읽지 않는 exports 객체를 빼는 변경)의 몫이 함께 들어 있다.
- **지키는 테스트**: `tests/integration/tests/plain-modules.test.ts`, `import-order-in-wrappers.test.ts`.

### D113: React Native 에서 화살표 함수와 generator 는 그대로 두고 `let` · `const` 는 언제나 낮춘다 (2026-12-26)
- **결정**: `platform: 'react-native'` 는 `rnVersion` 과 상관없이 화살표 함수와 generator 를 다운레벨하지 않는다. `let` · `const` 는 모든 버전에서 `var` 로 바꾼다. 규칙은 `fromHermesPreset` 과 `RN_DOC_SUPPORTED`(`src/transformer/compat.zig`)에 있다.
- **방법**: 작은 프로그램 60개를 React Native 0.72 · 0.74 · 0.76 · 0.77 · 0.78 · 0.79 · 0.83 · 0.84 · 0.85 · 0.89 에 들어 있는 Hermes 에서 그대로 실행하고 결과를 Node 와 비교했다(2026-12-26).

  | 문법 | 결과 |
  | --- | --- |
  | 화살표 함수 · generator | 열 버전 모두 Node 와 같다. 낮춘 코드는 다르다: 화살표 함수에 `new` 가 되고, generator 가 `[object Object]` 다 |
  | `let` · `const` | 열 버전 모두 다르다. 반복문 안의 클로저가 마지막 값만 보고, 선언 전에 읽어도 `ReferenceError` 가 없다. 0.83 까지는 안쪽 블록의 같은 이름이 바깥 변수를 덮어쓰고 `const` 에 다시 넣을 수 있다 |
  | `class` · `async` 함수 | 0.83 까지는 `hermesc` 가 거부한다. 0.84 부터는 Node 와 같다. 다만 선언 전에 읽은 클래스가 `ReferenceError` 대신 `undefined` 다 |
- **이전 결정 (#1299)**: Hermes 가 "객체 안의 화살표 함수 뒤에 오는 속성을 빠뜨린다"고 보고 화살표 함수를 모두 낮췄다. 그때 문제가 된 객체(React Native 의 `NativeAnimatedHelper.js` 의 `API`)를 화살표 함수 그대로 열 버전에서 실행해 보면 메서드 24개가 모두 있다. 원인은 화살표 함수가 아니었다.
- **크기** (RN 예제 앱, minify): 두 문법을 그대로 두면 JavaScript 가 36,580바이트(1.7%) 작다. 바이트코드는 0.79 · 0.83 에서 8,340바이트, 0.84 · 0.89 에서 1,300바이트 작다.
- **지키는 테스트**: `tests/integration/tests/react-native-syntax.test.ts`, `closures-in-generator-loops.test.ts`(`let` 이 없어 함수로 옮긴 반복문 본문의 `yield`). **`let` · `const` 를 그대로 두려면** 새 엔진이 위의 표를 통과해야 한다.

### D114: 이름이 지나가는 파일은 호출이나 대입뿐인 문장을 실행한다 (2026-12-26)
- **결정**: `"sideEffects": false` 인 파일에서 남의 이름만 가져다 쓰면 그 파일은 필요 없다. 다만 이름이 지나온 파일마다, 호출이나 대입 하나뿐이면서 해로울 수 있는(D109) 문장은 실행한다. 그 문장이 읽는 것과 그 파일이 import 하는 것도 함께 실행한다. 판정은 `src/bundler/domain/tree_shaking/passed_files.zig` 한 곳이다.
- **선언은 이유가 아니다**: `export const { parse } = syntax`, `const own = make()`, 클래스와 함수. 값을 쓰는 곳이 있으면 그때 남는다.
- **자기 선언만 바꾸는 문장도 이유가 아니다**: `Foo.displayName = 'Foo'`, `Foo.prototype.m = …`, 낮춘 enum 과 namespace 의 본문, `Object.defineProperty(Foo, …)`, 데코레이터 같은 헬퍼 호출. 그 선언을 쓰지 않으면 아무도 보지 못한다. 남의 이름을 바꾸는 문장(`Table.Column = Column`)은 실행한다.
- **조건 · 반복 · 블록 · 바로 부르는 함수는 이유가 아니다**: `if (…) { … }`, `a && b()`, `for (…) { … }`, `(() => { … })()` 의 안쪽은 보지 않는다. 이런 문장은 보통 지금 어디서 도는지(개발 모드, 브라우저)를 묻는다. 처음에는 이것들도 실행했는데, `import { ref } from 'vue'` 가 12KB 에서 31KB 로(0.1.10 은 12KB), `@angular/core` 의 이름 하나가 37KB 에서 334KB 로 커졌다. 다시 넓히지 않는다.
- **상수는 지나가지 않는다**: `export const version = '1.0'` 같은 값은 읽는 곳에 옮겨 적는다. 그 파일에서 쓰는 이름이 그것뿐이면 파일을 실행하지 않는다.
- **이유**: 2026-12-26 에 "이름만 지나가는 파일은 실행하지 않는다"(d3, css-tree)로 바꾸면서 zod 의 오류 문구가 사라졌다. zod 는 `"sideEffects": false` 이면서 배럴에 `config(en());` 를 둔다. 개발할 때는 번들하지 않으니 `Invalid input` 은 배포한 뒤에야 보인다. 부르기만 하는 문장은 그 효과 때문에 있는 것이다.
- **비교**: Rolldown · Rspack · webpack 은 이런 문장도 건너뛴다. esbuild 는 `import { z }` 에서는 실행하고 `import * as z` 에서는 건너뛴다. 0.1.10 은 실행했다(`--minify` 를 붙이면 zod 가 다른 이유로 아예 멈췄다).
- **지키는 테스트**: `side-effect-free-files.test.ts`(경계의 양쪽), `native-behavior-modules.test.ts` 의 "a barrel with code of its own …", `zod-messages.test.ts`.

### D115: 개발 번들의 코드는 다른 모듈을 번호로 부른다 (2026-12-26)
- **결정**: 한 파일로 된 개발 번들에서 모듈을 시작하는 호출은 `__zntc_run(12)` · `__zntc_fn(12)()`, exports 객체는 `$_12` 다. 모듈의 ID(경로)는 레지스트리의 키이자 스택 트레이스에 보이는 함수 이름으로 모듈마다 한 번만 적는다.
- **이유**: 전에는 부를 때마다 절대 경로와 확인용 클로저를 적었다(`__zntc_guarded(function(){return __zntc_modules["/…/react-native/Libraries/…"].fn()})`). RN 예제 앱(모듈 1,061개)에서 9,000번쯤이고 1.6MB 였다. 경로로 만든 이름(`exports_react_native_Libraries_…`)이 0.8MB 였다.
- **번호는 갱신의 주소가 아니다**: 갱신은 지금처럼 ID 로 모듈을 찾는다. 앱이 실행하는 번들은 서버를 다시 띄우기 전의 것일 수 있고, 그때는 같은 번호가 다른 모듈이다. 그래서 갱신 코드는 자기가 쓰는 번호와 ID 의 표를 맨 앞에 싣는다.
- **번호를 다시 쓰지 않는 이유**: 바뀌지 않은 모듈의 코드는 앞선 빌드의 것을 그대로 쓴다. 사라진 파일의 번호를 새 파일이 받으면 그 코드가 엉뚱한 모듈을 부른다. 번호를 빌드마다 새로 매기면 바뀌지 않은 모듈의 코드도 달라져서 모두 갱신에 실린다. 그래서 번호표는 캐시와 따로 감시 세션이 갖는다(`module_numbers.zig`).
- **적용하지 않는 곳**: 청크로 나눈 개발 출력(`splitting` 과 `lazy`)은 ID 로 부른다. 청크마다 따로 불러오고 따로 갱신된다.
- **크기와 속도** (React Native 예제 앱, 개발, 전 → 후): JavaScript 7,994,016 → 5,615,108바이트, 바이트코드 5,186,016 → 4,519,916바이트. 첫 화면까지의 CPU 시간(Mac, 작은 앱, 7회 중 최소)은 0.79 에서 0.39 → 0.33초, 0.85 에서 0.39 → 0.30초, 0.89 에서 0.33 → 0.29초. 저장부터 갱신이 나가기까지의 시간은 측정 오차 안에서 같다(약 60ms).
- **지키는 테스트**: `tests/integration/tests/hmr-imports.test.ts` 의 "the bundle comes from an earlier server" · "the bundle names the path of a file once", `src/bundler/tests/hmr_session_test.zig`.

### D116: CommonJS 파일이 묻는 `require` · `module` · `exports` 는 Node 와 같다 (2026-12-26)
- **결정**: CommonJS 파일에서 선언하지 않은 `typeof require` 는 `"function"`, `typeof module` · `typeof exports` 는 `"object"`, `typeof define` 는 `"undefined"` 로 바꾼다. 플랫폼 · 포맷 · 개발 빌드를 가리지 않는다. 규칙은 `src/transformer/host_names.zig` 한 곳에 있다.
- **이유**: 파일을 함수로 감싸고 `require("./x")` 를 바꾸면서 `typeof require` 는 그대로 두었다. 브라우저에는 `require` 가 없으므로 UMD 파일이 전역 변수를 찾는 길로 갔다. `import 'moment/locale/ko'` 가 멈춘 것이 그 예다. Node 로 실행하면 `iife` 와 `cjs` 출력은 우연히 맞았다.
- **값으로 읽는 `require`** (`typeof require == 'function' && require`, `require(path)`, `require.main`): `typeof` 가 "function" 이면 이것도 있어야 한다. `cjs` 는 그대로 쓰고, Node 용 `esm` 은 `createRequire` 로 만든 `require` 를 앞에 둔다. 나머지는 `__runtimeRequire` 를 읽는다. 실행하는 곳에 `require` 가 있으면 그것이고(Electron), 없으면 `MODULE_NOT_FOUND` 를 던지는 함수다.
- **`__filename` · `__dirname`**: Node 용 `esm` 에서는 `import.meta.filename` · `import.meta.dirname` 이다(Node 20.11부터 있다). ES 모듈에는 그 이름이 없어서 typescript 를 넣은 번들이 시작할 때 멈췄다. `cjs` 와 같이 원래 파일이 아니라 출력 파일의 경로다. Rspack 과 Bun 도 이 이름을 바꾸고, esbuild 와 Rolldown 은 그대로 두어 멈춘다.
- **ES 모듈**: `.mjs` 나 `"type": "module"` 이면 Node 처럼 그대로 둔다. 그 밖의 `import` 가 있는 `.js` 는 번들러만 읽는 파일이므로 `require` 가 있다(`isNodeEsm` 과 같은 기준, D090). React Native 는 Metro 가 모든 모듈에 `require` 를 주므로 모두 "function" 이다.
- **비교**: webpack 과 Rspack 은 CommonJS 와 형식이 없는 `.js` 에서 모든 포맷에 상수를 쓴다. Bun 은 언제나 상수다. esbuild 는 `esm` 과 `iife` 에서 `typeof __require` 이고 `cjs` 에서는 그대로 둔다. Rolldown 은 `esm` 에서만 고친다. `define` 은 webpack 만 다룬다(자기 AMD 로더로 바꾼다). 그대로 두면 RequireJS 나 Monaco 가 있는 페이지에서 `define` 을 먼저 묻는 UMD 파일이 번들 밖에 등록되고 import 한 값은 비어 있다.
- **바꾸지 않는 경우**: 파일이 그 이름을 선언하거나 값을 넣을 때(`exports = module.exports = …` 이면 `typeof exports` 만), `with` 안, worklet 안.
- **지키는 테스트**: `tests/integration/tests/commonjs-host-names.test.ts` 는 `require` 가 없는 곳에서 출력을 실행한다.

### D117: 처리한 스타일은 원본 옆의 이름을 쓰고, 내용만 다른 곳에서 읽는다 (2026-12-26)
- **결정**: 앱을 임시 폴더에 복사하지 않는다. Sass · PostCSS · CSS Modules 의 결과만 임시 폴더의 같은 경로에 쓰고, 번들러는 모듈의 내용을 읽을 때만 그 파일을 연다(`types.PreparedStyles`, `Module.diskPath`). 앱 안과 앱 밖의 스타일이 같은 길을 간다.
- **이유**: 파일이 25,000개인 앱에서 복사를 없애자 빌드가 약 11초에서 1.6초가 됐다. 복사본의 경로를 원본으로 되돌리는 코드가 오류 문구 · 감시 · 플러그인마다 필요했고, metafile 에는 임시 폴더가 그대로 남았다. 임시 폴더의 이름은 빌드마다 달라서, 경로로 만드는 청크 이름과 디스크 캐시의 키도 매번 달라졌다.
- **검토하고 버린 방식**:
  - *결과에 따로 이름을 주고 해석 단계에서 연결* (`look.scss.zntc.css`, 앱 밖 스타일이 쓰던 방식): 이름이 영역 주석 · 변수 이름 · 청크 이름 · `?url` 의 파일 이름에 드러나 출력이 달라진다. 소스맵과 metafile 에 임시 폴더의 경로가 들어가 빌드할 때마다 결과가 달랐다.
  - *번들러가 알려 준 스타일만 처리*: 앱 안의 스타일까지 그렇게 하면 모든 앱을 두 번 번들한다. 폴더를 한 번 훑는 데는 파일 25,000개에 0.1초가 안 걸린다. 앱 밖의 스타일은 번들러만 알 수 있어 지금도 이렇게 한다.
  - *소스 글자에서 `"x.scss"` 를 바꿔치기*, *폴더를 링크로 재현*: 무관한 문자열이 바뀌고, 개발 중에 생긴 파일을 못 찾는다.
- **달라진 것**: PostCSS 플러그인이 `@import "./look.css"` 를 직접 읽는데 `look.scss` 만 있으면 찾지 못한다. 복사본에는 컴파일한 파일이 있어서 되던 것이다. 오류 문구가 `look.scss` 를 알려 준다.
- **지키는 테스트**: `packages/core/test/cli/app-builder/styles/in-place.ts`, `packages/web/src/dev-controller.test.ts`.

### Phase 6 (Advanced) 미결정 사항
- 개발 서버 고급 기능 (증분 재빌드, 프레임워크 통합)
