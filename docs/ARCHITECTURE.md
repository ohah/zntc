# Architecture

## 트랜스파일 파이프라인
```
Input (.ts/.tsx/.js/.jsx)
  → Scanner (토큰 스트림, SIMD 최적화)
  → Parser (AST, 24B 고정 노드, 인덱스 기반)
  → Semantic Analyzer (스코프 + 심볼 + 검증)
  → Transformer (TS 스트리핑, ES 다운레벨링, JSX, decorator)
  → AST Folder (상시: constant folding, dead branch DCE; --minify 시 boolean peephole)
  → Codegen (JavaScript + SourceMap V3)
  → Output (.js + .js.map)
```

## 번들러 파이프라인
```
Entry Points
  → Resolver (경로 → 파일, node_modules, package.json exports)
  → Module Graph (BFS 파싱, DFS exec_index, 순환 감지)
  → Linker (스코프 호이스팅, 심볼 바인딩, 이름 충돌 해결)
  → Tree Shaker (export 추적, @__PURE__, sideEffects, fixpoint, StmtInfo 도달성)
  → Chunker (BitSet 도달 가능성, 공통 청크 추출)
  → Emitter (모듈별 transform+codegen, StmtInfo DCE, ESM/CJS/IIFE 출력)
  → Output (bundle.js + chunks + .map)
```

### 번들러의 포트와 어댑터

CLI·N-API·WASM과 개발 서버는 [공개 API](../src/bundler/mod.zig)를 통해 빌드한다.
[조립 지점](../src/bundler/composition.zig)이 기본 파일시스템과 내장 플러그인, 런타임, 캐시 구현을
선택한다. [빌드](../src/bundler/application/build.zig)는 이 설정을 받아 실행한다.
호출자는 `BundleOptions.filesystem`과 `module_cache`, `runtime`으로 개별 빌드의 구현을 교체할 수 있다.
해석기·모듈 그래프·Worker는 같은 입력 제공자를 사용한다. 외부 해석기의 파일시스템이
다르거나 외부 그래프가 다른 해석기의 캐시를 사용하면 실행 전에 오류를 반환한다.
직접 `ResolveCache.init`을 호출할 때는 `.inputs = bundler.default_inputs`로 기본 구성을
선택할 수 있다. 증분 빌드에서 파일시스템을 바꾸려면 먼저 `IncrementalBundler.reset()`을
호출한다. 이때 그래프가 빌린 경로를 해제한 뒤 해석기와 모듈 캐시를 비운다.

[입력 수집](../src/bundler/application/inputs.zig)은 감시와 출력 보호에 같은 경로 목록을 사용한다.
해석기는 패키지 메타데이터와 진입점 선택에 사용한 파일을 [캐시와 함께 보관](../src/bundler/domain/dependency/input_set.zig)한다.
선택되지 않은 CommonJS 후보와 누락되거나 파싱에 실패한 매니페스트도 포함한다.
상위 폴더의 설정을 적용한 경우에도 더 가까운 `package.json`이 생기면 해석을 다시 한다. React Refresh 런타임과
React Native 배율 이미지의 경우 새 파일이 생기면 결과가 달라지는 후보 경로도 등록한다.
Worker가 종료되기 전에 부모가 해당 경로를 복사한다. 모듈과 보조 입력 양쪽에 해당하는
파일은 전체 재빌드 대상으로 처리한다. 지연 로딩으로 읽지 않은 진입점도 출력 보호 대상이다.

[공통 증분 세션](../src/bundler/application/incremental.zig)은 CLI, N-API, 개발 서버가 사용하는
해석기, 모듈 저장소, 그래프, 코드 캐시와 이름 스냅샷을 관리한다. 보조 입력이 바뀌거나
빌드 오류 후 재시도할 때 이전 해석 결과와 그래프를 함께 버린다. 기본적으로 100회마다
캐시를 새로 만든다.

[감시 빌드](../src/bundler/application/watch.zig)는 세 호스트가 공유하는 진행 순서다. 변경을 받아
빌드하고, 출력을 쓰고, 감시 목록을 새 입력에 맞춘 뒤 결과를 알린다. 소비자가 마지막으로 받은 모듈
코드는 세션이 기억한다. 출력이나 전달에 실패하면 그 코드를 그대로 두고, 다시 도착할 때까지 전체
출력을 만든다. 새로 고침이 필요한지, 모듈 몇 개만 바꾸면 되는지도 세션이 정한다. 호스트는 변경 감지,
출력, 알림만 맡는다.

| 호스트 | 변경 감지 | 알림 |
| --- | --- | --- |
| [네이티브 CLI](../src/cli/bundle.zig) | 수정 시각 확인 | 터미널 또는 NDJSON |
| [N-API](../packages/core/src/napi/watch.zig) | [ChangeFeed](../src/server/change_feed.zig): OS 이벤트와 내용 해시 | JS 콜백 |
| [개발 서버](../src/server/dev_watch.zig) | OS 이벤트. 번들에 없는 CSS는 빌드 없이 교체 | WebSocket과 SSE |

빌드 오류의 문구는 [report.zig](../src/bundler/application/report.zig)가 정한다. 호스트는 한 줄 텍스트,
터미널용 여러 줄, 오버레이 메시지 중 형식만 고른다. JS 쪽에서는
[build-errors.ts](../packages/core/src/build-errors.ts)가 같은 역할을 한다. 경계 검사
`scripts/audit-bundler-boundaries.zig`는 호스트가 진단을 직접 읽어 문구를 만들거나, 전달 상태를
직접 다루거나, 파일 변경을 따로 기다리는 코드를 막는다.

파일 기반 TypeScript 설정은 [호스트의 설정 관리 코드](../src/server/watch_config.zig)가 읽는다.
명시한 프로젝트나 자동 탐색 결과와 함께 아직 없는 가까운 후보, `extends` 대상도 추적한다.
설정이 바뀌면 새 옵션을 계산하고 이전 설정을 빌린 컴파일러를 먼저 해제한다.
이후 이전 설정의 메모리를 반환하고 새 옵션으로 빌드한다. 네이티브 CLI의
`zntc.config.json`은 출력 옵션에도 영향을 주므로 원래 인자를 다시 파싱한다.
이때 이미 기록한 출력 목록은 유지하고 출력 디렉터리를 다시 비우지 않는다.

[환경 변수 정책](../src/app/env/policy.zig)은 파일 우선순위, 파싱, 접두사 필터링,
기본 URL 정규화와 HTML·JS에서 공유하는 환경 값의 생성을 담당한다.
[환경 로더](../src/app/env/load.zig)는 호출자가 넘긴 읽기 함수와 셸 조회 함수를 사용한다.
[네이티브 어댑터](../src/app/env.zig)는 디스크와 프로세스 환경을 연결한다.
[JS 어댑터](../packages/core/src/load-env.ts)는 [N-API](../packages/core/src/napi/env.zig)를 통해
같은 로더를 호출한다. 이때 아직 없는 파일도 생성 시 감지하도록 읽기 전에 후보 경로를 등록한다.
워크스페이스를 포함한 JS CLI는 설정 함수 실행 전에 얻은 값을 앱 빌드와 개발 서버에 전달한다.

[HTML 처리](../src/app/html.zig)는 원문에서 찾은 URL 속성의 위치를 기준으로 수정한다.
같은 경로가 여러 번 나와도 각 위치를 한 번만 치환한다. `preload`나 `srcset`처럼
이미 해석한 URL과 값이 같은 속성에는 같은 결과를 적용한다. [앱 빌더](../src/app/build.zig)는
빌드와 개발 서버에서 같은 규칙으로 연결된 스타일시트와 이미지를 출력한다.
JS 개발 서버는 연결된 CSS를 따로 쓰지 않고, PostCSS 처리 후 이 빌더에게 URL을 다시 계산하게 한다.
이때 HMR 코드가 들어간 HTML은 그대로 유지한다. CSS에 새로 추가한 이미지가 HTML이나
`public`의 파일과 이름이 같으면 CSS용 파일명에 내용 해시를 붙여 기존 주소를 보호한다.

Sass, PostCSS, CSS Modules는 빌드 전에 JS가 처리한다([pipeline.ts](../packages/web/src/style/pipeline.ts)).
원본은 있는 자리에서 읽고, 결과만 임시 폴더의 같은 경로에 쓴다([prepared.ts](../packages/web/src/style/prepared.ts)).
번들러의 모듈은 원본 옆의 이름을 그대로 쓰고(`look.scss` → `look.css.js`와 `look.css`) 내용만 임시 폴더에서 읽는다.
이름은 `Module.filePath()`, 읽고 감시하는 파일은 `Module.diskPath()`다. 그래서 상대 경로, `package.json`, 소스맵, metafile,
오류 문구가 따로 바꾸지 않아도 모두 원본 기준이다. 이유는 [D117](./DECISIONS.md)에 있다.

네이티브 개발 서버는 HTML과 환경 파일, HTML에 연결된 스타일시트의 변경을 감시한다.
감시 대상을 교체하는 동안 발생한 HTML·환경 파일 변경도 마지막으로 읽은 상태와 대조한다.
새 설정은 다음 요청부터 적용한다. HTML에서 진입 스크립트 경로를 바꾸려면 서버를 다시 시작해야 한다.

CLI와 N-API는 그래프의 경로가 바뀌어도 사용자가 지정한 감시 폴더의 파일을 유지한다.
감시 폴더의 포함·제외 규칙은 [공통 스캐너](../src/server/watch_scan.zig)에서 판정한다.
JS CLI의 `--watch`와 `--bundle --serve`도 같은 세션을 사용한다. 네이티브 감시기는
구독 갱신을 마친 뒤 JS에 빌드 결과를 전달한다. JS는 단발 빌드와 같은 경로로 출력을
검증하고 실제로 쓴 파일 목록과 재시도 여부를 돌려준다. 감시기는 이 응답을 받은 뒤
폴더를 다시 스캔한다. 이렇게 하면 출력 중간에 오류가 나도 이미 쓴 파일이 재빌드를
유발하지 않는다. 모듈 그래프에 속한 입력은 계속 감시한다. 개발 서버는 첫 빌드 결과를
처리한 뒤 요청을 받고 JS와 CSS가 동시에 바뀌면 스타일 파일도 함께 갱신한다.

디버그 로그는 [공통 범주](../src/debug_category.zig)를 사용한다. 기본 런타임은 빌드 시작 때
활성 범주를 읽는다. 도메인은 이 값으로 로그를 걸러 내고 진단 포트로 메시지를 보낸다.
사용자 런타임은 호스트의 전역 로그 설정을 변경하지 않고 별도의 출력 대상을 지정할 수 있다.

[phases.zig](../src/bundler/application/phases.zig)가 그래프 탐색, 링크, 이름 재사용,
트리 셰이킹과 출력 준비 순서를 관리한다. 증분 빌드는 변경된 모듈의 ID를 복사한 뒤
그래프가 할당한 인덱스를 반환한다. 일반 빌드와 Worker는 그래프 설정, 시작 모듈 순서,
링커 설정과 ES5 초기화 처리를 공유한다. Worker는 단일 파일을 생성하며 부모의 청크
분할, 개발 서버, 진입점 오류 처리 설정은 적용하지 않는다.

심볼과 청크의 소유권은 컴파일러에서 검증한다. [wrapper_edge.zig](../src/bundler/domain/analysis/wrapper_edge.zig)는
정의 모듈과 시맨틱 분석의 소유권 토큰, 심볼 ID를 대조한다. 트리 셰이커는
[링커 어댑터](../src/bundler/domain/linking/shake_access.zig)를 통해 내보내기와 상수를 조회한다.
링커에는 분석 결과의 [읽기 전용 뷰](../src/bundler/domain/analysis/reachability.zig)를 빌려주고
분석기 해제 전에 연결을 끊는다. 링크 후 런타임 코드를 추가할 때는
[문장 갱신 인터페이스](../src/bundler/domain/analysis/statement_updates.zig)로 같은 그래프의
문장 정보와 도달성만 갱신한다. 이름을 다시 계산하는 조건은
[finalization.zig](../src/bundler/domain/finalization.zig)에서 관리한다.

| 경계 | 코어가 정하는 계약 | 어댑터 |
| --- | --- | --- |
| 입력 | [FileSystem](../src/bundler/ports/filesystem.zig)으로 읽기, 크기 제한, 파일 유무 확인 | [Native의 `RealFS`와 WASM 호스트의 `VirtualFS`](../src/bundler/adapters/filesystem/filesystem.zig) |
| 실행 환경 | [Runtime](../src/bundler/ports/runtime.zig)이 그래프에 병렬도와 환경 설정을 넘기고 진단을 전달 | [기본 런타임](../src/bundler/adapters/runtime.zig)이 CPU 개수와 환경을 조회하고 경고와 심볼 진단을 출력 |
| 모듈 캐시 | [ModuleCache](../src/bundler/ports/module_cache.zig)의 load와 store | 호스트가 주입한 구현 또는 [디스크 캐시](../src/bundler/adapters/cache/module_cache.zig). 읽기 실패 시 재파싱하고 저장 실패는 빌드에 영향을 주지 않는다. |
| 플러그인 | [Plugin](../src/bundler/ports/plugin.zig)과 [ModuleLookup](../src/bundler/domain/types.zig) | 네이티브 훅과 N-API 브리지. manualChunks의 모듈 조회는 콜백이 끝나면 만료된다. |
| 진단 | [diagnostic_policy.zig](../src/bundler/domain/diagnostic_policy.zig)가 오류와 출력 차단 여부 결정, [report.zig](../src/bundler/application/report.zig)가 문구 결정 | 터미널, 오버레이, JS 오류 객체, WASM 오류 메시지 |
| 감시 | [watch.zig](../src/bundler/application/watch.zig)의 `run`이 진행 순서를, `reconcile`이 감시할 입력을 결정 | CLI, N-API, 개발 서버의 변경 감지와 알림 |
| 번들 출력 | [publication.zig](../src/bundler/application/publication.zig)의 `publish`가 단일 번들 또는 분할 청크, 각 소스맵, 자산 순서로 `write(Artifact)` 호출 | CLI와 앱의 [DiskOutput](../src/bundler/adapters/output/disk.zig), N-API의 `JsOutput`과 `WatchOutput`, WASM의 `ChunkJson` |
| JS 파일 저장 | `writeOutputArtifacts`가 출력 경로와 입력 덮어쓰기를 검사하고 청크의 상대 경로 유지 | JS CLI와 `build`, `buildSync`가 공유 |

빌드마다 호스트의 환경 설정과 요청한 디버그 범주를 합쳐 그래프에 보관한다.
워커와 내부 트랜스파일은 같은 설정을 사용한다. 선언 병합처럼 출력이 바뀌는 옵션은
메모리와 디스크 캐시 키에 포함한다. 진단 수집기는 빌드가 끝날 때까지 빌려 쓰며
AST 직렬화에서 제외한다. 심볼 검사 결과를 stderr에 쓰는 코드는
[심볼 보고서 어댑터](../src/bundler/adapters/symbol_reports.zig)에 있다.

`Artifact`의 바이트와 청크 정보는 호출 중에 빌려 쓴다. 호출 뒤에도 보관할
데이터는 어댑터가 복사한다. WASM ABI 8의 `build_chunks`는 Worker와 자산, 요청한 소스맵까지 전달한다.
단일 파일용 JS `build()`는 추가 산출물을 `files`로 반환한다. 분할 및 모듈 보존 빌드에는
`buildChunks()`를 사용한다. HMR의 `module_delta`는 기존 전체 번들을 교체하지 않는다.

출력 가능 여부는 로그 필터를 적용하기 전 진단으로 판단한다. CLI는 해석되지 않은
import를 외부 참조로 남기고 오류 종료할 수 있다. Worker 스크립트를 생성하지
못했다면 그 Worker를 참조하는 부모 번들도 저장하지 않는다. JS API의 파일 쓰기와 앱 빌드는
오류가 하나라도 있으면 중단한다. 감시 모드에서 저장 실패는 컴파일 진단과 별도로
보고한다. 저장 전에 원본 입력, 디렉터리 탈출, 같은 경로를 가리키는 출력, 정리 대상과의
충돌을 검사한다. `allowOverwrite`는 입력 파일 덮어쓰기만 허용한다. N-API는 `outputError`를 전달하고 다음 변경에서 전체 출력을 다시 시도한다.
저장에 성공해야 디버거의 소스맵도 바뀐다. 디스크 쓰기가 중간에 실패하면 남은
쓰기를 중단하며 이미 쓴 파일은 되돌리지 않는다.

JS 플러그인의 컨텍스트 객체는 같은 빌드에서 유지된다. 모듈 조회, 경로 해석, 파일
등록과 이름 조회는 호출 중인 훅에만 연결된다. 비동기 훅이 끝나면 그 훅에서 만든
후속 작업도 네이티브 핸들을 사용할 수 없다. 증분 캐시는 파싱 메모리를 그래프에 넘긴
항목을 재사용하지 않는다. 중간에 실패한 경우에는 다음 빌드에서 다시 파싱한다.

이름 축약 보고서는 빌드 결과의 JSON으로 전달한다. CLI가 파일 경로 충돌과
진단을 확인한 뒤 저장한다. 코어에서 보고서 파일을 열지 않는다.

변경을 푸시하기 전과 CI에서 `bun run audit:bundler`와 같은 검사를 실행한다.
[검사기](../scripts/audit-bundler-boundaries.zig)는 Zig 구문 트리에서 테스트 전용
선언을 구분하고 호스트 역참조, 직접 파일 접근, 링커와 트리 셰이커 사이의 직접 의존,
훅 수명주기 중복 호출을 검사한다. `src`, `packages/core/src`, `packages/wasm/src`에서
호스트의 증분 상태 직접 관리, 내부 구현으로의 우회 참조와 코어의 직접 로그 출력,
환경 접근 및 CPU 개수 조회도 검사한다. 실행 시 동작과 포인터 수명은 별도 테스트로 확인한다.

## 메모리 관리 (파일당 Arena)
```
Per-File Arena (단일 할당자, 파일 처리 후 한 번에 해제)
  ├─ Scanner: comments, line_offsets
  ├─ Parser: AST nodes (인덱스 기반, 24B 고정)
  ├─ Semantic: scope chain, symbols
  ├─ Transformer: new_ast
  └─ Codegen: code string, sourcemap
```

번들러에서는 모듈의 Arena 가 모듈만큼 오래 산다. 그래서 파일을 읽는 동안(파싱·의미 분석·변환)에는 임시 Arena 를
쓰고, 끝나면 모듈이 가리키는 것만 모듈의 Arena 로 옮긴다(`src/util/relocation.zig`). 임시 Arena 는 바로 버린다.
`Module` 에 필드를 새로 넣으면 저절로 함께 옮겨지고, 옮길 줄 모르는 종류의 포인터는 컴파일 오류가 된다.

## Architecture Decisions (요약, 전체는 [DECISIONS.md](./DECISIONS.md) 참조)

### Lexer Design (D015, D019, D025, D026, D034-D036)
- **토큰 enum**: oxc 방식 — u8 플랫 enum (현재 `Kind` 멤버 142개). 숫자 11가지 세분화. **TS contextual 키워드(`type`/`namespace`/`as`/`readonly` 등)는 개별 토큰이 아니라 일반 식별자**로 토큰화하고 파서가 문자열 비교로 판별 (D034 갱신 — 아래 참조)
- **소스 위치**: start + end byte offset (8바이트). line/column은 line offset 테이블에서 lazy 계산 (byte column)
- **문자열 인코딩**: UTF-8 직접 순회. (D035 의 "lazy UTF-16" 변환은 현재 렉서에 없음 — 문자열/컬럼 모두 byte 기반)
- **렉서-파서 연동**: 파서가 렉서 호출 + 옵션으로 토큰 저장
- **SIMD**: Zig @Vector로 공백 스킵, 식별자 스캔, 문자열 스캔
- **추가 기능**: hashbang, BOM, 유니코드 식별자, `@__PURE__` 추적, JSX pragma 감지. (import attributes `with`/`assert` 는 렉서가 아니라 파서가 contextual identifier 로 처리 — `parseImportAttributes`)

### Memory Strategy (D004)
- Phase-based arena allocator
- AST 노드는 포인터 대신 인덱스 기반 참조 (use-after-free 방지)
- **Backing allocator**: mimalloc (v3.2.8, vendor/mimalloc)
  - Debug: GPA (leak detection, double-free 감지)
  - ReleaseFast/ReleaseSafe: mimalloc (스레드별 힙 자동 격리, 페이지 캐싱)
  - GPA → c_allocator 전환으로 번들 200모듈 267ms → 30ms, mimalloc으로 추가 개선
  - GPA의 page_allocator(mmap 직접 호출)가 page fault 164K를 일으킨 것이 병목이었음
- **mimalloc 기본 API 사용 (mi_malloc/mi_free)**: Bun처럼 명시적 mi_heap API는 미사용
  - mimalloc 내부에서 자동으로 스레드별 힙 격리 수행
  - ZNTC의 모듈별 Arena가 이미 스레드 내 일괄 해제를 담당
  - 수천 개 파일 번들링에서 병목 관찰 시 mi_heap API(힙 단위 일괄 해제)로 전환 검토

### Parser Design
- 단일 `Parser` struct 를 런타임 필드(`is_jsx`/`is_flow`/`source_mode`)로 분기. `configureFromExtension()`(CLI) / `configureForBundler()`(번들러) 가 확장자에 맞춰 설정 (comptime 파서 분리 아님 — 초기 설계에서 변경됨)
- 에러 복구 지원 (첫 에러에서 멈추지 않음)
- Test262로 정합성 검증
- **Context**: packed struct(u8) — ECMAScript 문법 파라미터 8개만. SavedState로 함수 경계 save/restore.
- **Cover Grammar**: expression → assignment target 노드 변환. setTag로 24B 노드의 태그만 교체.
- **AST 정규화**: function/method/arrow params는 모두 `formal_parameters` 노드로 wrap (arrow 기준 통일). `Ast.functionParamsList()` 로 태그 무관 unwrap. 범용 리스트 순회는 `visitExtraList(NodeList)` 시그니처. Class `get x() {} / set x() {}` 는 object와 동일하게 `method_definition + flags 0x02/0x04` (별도 태그 없음). `accessor_property` 태그는 TC39 auto-accessor 필드 전용.

### TypeScript/Flow Handling (D002, D005, D024, D103)
- 타입 체크 안 함 (스트리핑만)
- TS 5.8까지 전체 지원
- ✅ Flow: TIER 1+2+3 타입 스트리핑 완료 (flow.zig 독립 구현, Metro 410/410 통과. 상세: [FLOW.md](./FLOW.md))
- ✅ Legacy decorator 구현 완료 (experimentalDecorators)
- Stage 3 decorator: 후순위 (스펙 안정화 후)
- **Type-level function param name 보존** (D103, 2026-05-04): TS / Flow 양쪽의 `(name: T) => Return` 형태에서 `name` 을 AST 에 보존 (`ts_property_signature` / `flow_property_signature` 의 `[key, type_ann, flags]` layout). codegen plugin (#2462) 등 type-aware consumer 가 source-text fallback 없이 AST 직접 접근. esbuild/Bun 의 strip-only 정책에서 부분 이탈 — oxc/swc/babel/hermes 와 일관성. 다른 type 노드 (conditional / indexed access / keyof 등) 는 strip 정책 그대로.

### Output (D006, D008, D009, D012)
- ESM + CJS + IIFE + UMD + AMD (AMD 도 구현·CLI `--format=amd` 노출됨 — D027 갱신)
- JSX Classic + Automatic 둘 다
- 소스맵: `linked` (기본) + `external` + `inline` (D009 의 명칭 `external`/`hidden` 에서 현재는 `linked`/`external`/`inline` 로 변경됨)
- 에러 출력: 코드 프레임 + JSON

### Transformer Design (D041-D043)
- 단일 AST 를 append-only 로 in-place 변환 (transpile 경로는 `initFromOwnedAst` 로 parser.ast ownership 을 양도받아 deep clone 회피 — RFC_TRANSFORMER_OWN_AST). 초기 D041 "새 AST 빌드" 모델에서 변경됨
- Switch 기반 visitor + comptime 보조 (esbuild/Bun 방식). 성능 핵심은 메모리 레이아웃
- 주 패스는 단일 순회로 변환 우선순위 제어. 단, ES2015 default/object-spread params 다운레벨이 켜진 경우 `lowerAllFunctionParams` 가 전체 노드를 한 번 더 순회한다 (조건부 2-pass)

### Codegen Design (D044-D046)
- Tab 기본 + Space 옵션 (oxc 방식). IndentChar enum으로 Tab/Space 선택
- 출력 줄바꿈은 항상 `\n`. (D045 의 CRLF 옵션은 `CodegenOptions.newline` 필드만 존재하고 CLI/NAPI/config 어디서도 할당되지 않아 현재 미동작 — 미구현 옵션)
- 소스맵 VLQ 자체 구현 (~30줄). 외부 의존성 없음
- 번들러 소스맵: AST span으로 원본→최종 직접 매핑 (esbuild 방식, 체이닝 불필요)

### Bundler Scope Hoisting & Interop
- **Symbol table** (#1328 완료): bundler 합성 심볼(default_export, cjs_exports, esm_init 등)은 전부 `semantic.Symbol`로 이전. bundler 잔여는 `AliasTable`(cross-module re-export redirect 전용). `SymbolRef = union { semantic, alias }`. mangler/rename 결정은 SymbolRef 기반이고, rename 결과는 build-scope 의 `RenameTable`(`SymbolID → name` 매핑)에 저장된다 — 문자열 이름 기반 해시맵(canonical_names) 폐기로 `"default"` 같은 예약어 충돌 원천 봉쇄
- **이름 충돌 해결**: `RenameTable` 이 emit/facade/dedup read 의 단일 출처. (과거 `Symbol.canonical_name` 필드 + `canonical_symbols` dirty list 구조는 RFC #3940 L.5c 에서 제거되고 `RenameTable` 로 이관됨)
- **CJS→ESM Interop**: Rolldown 방식 — Interop enum (babel/node) + ModuleDefFormat enum
  - ESM importer (.mjs/.mts/type:module) → `__toESM(req(), 1)` (Node 모드)
  - 기타 importer → `__toESM(req())` (Babel 모드, __esModule 존중)
- **export * default 제외**: ESM 스펙 15.2.3.5 준수 — `export *`는 default를 포함하지 않음
- **namespace barrel re-export**: `import * as X; export { X }` 패턴 → 인라인 객체 생성
- **.js Unambiguous 파싱**: oxc 방식 — import/export 유무로 module/script 자동 결정
- **Parser API**: `configureFromExtension()` (CLI) / `configureForBundler()` (번들러) 분리

### Tree-shaking Design (#458, #460)
- **1단계 (모듈 수준)**: fixpoint 방식 export 사용 추적 + sideEffects + 자동 순수 판별
- **2단계 (export 수준)**: purity.zig로 expression 순수성 분석 확장 (object/array/conditional/binary/unary/member)
  - export_default_declaration 순수성 검사 → 미사용 `export default { ... }` 제거 (tslib 패턴)
  - 재귀 깊이 128 제한 (stack overflow 방지)
- **StmtInfo (rolldown 방식)**: stmt_info.zig — 심볼 인덱스 기반 statement 도달성 분석
  - semantic analyzer의 `symbol_ids[node_index]` 재활용 → span 기반 이름 매칭 대체
  - import 문을 side-effect-free로 처리 → 미사용 import가 다른 코드를 reachable로 만들지 않음
  - emitter에서 transformer.ast + `transformer.symbol_ids`로 StmtInfo 구축 → linker rename 후에도 정확
  - cross-module import 필터: importer의 도달성으로 dead import binding 스킵

### AST Minifier Design
- **별도 패스 (oxc 방식)**: transformer 완료 후 ast를 in-place 수정
  - transformer 통합(esbuild 방식)은 visitNodeInner 복잡도 증가 + 테스트 격리 불가
  - 번들 경로에서는 minify 플래그와 무관하게 `!dev_mode` 면 항상 호출(#1552) — constant folding / dead-branch DCE 는 상시 동작하고 boolean peephole 등 일부만 `--minify` 게이트. (transpile 단독 경로에서는 옵션에 따름.) 위 "트랜스파일 파이프라인" 의 `AST Folder (상시 ...)` 와 일치
  - ast의 24B 고정 노드를 tag+data 교체로 in-place 수정 (추가 copy 없음)
- **파일 구조**: `src/transformer/minify.zig` (Phase별 분리 가능)
- **파이프라인**: Scanner → Parser → Semantic → Transformer → **Minifier** → Codegen
- **Phase 1: Constant folding** ✅ — `1+2`→`3`, `"a"+"b"`→`"ab"`, `!true`→`false`, `typeof "x"`→`"string"`
  - 결과가 원본보다 긴 경우 fold 안 함 (esbuild `ShouldFoldBinaryOperatorWhenMinifying` 기준)
  - NaN, Infinity, -0 등 특수값 처리
- **Phase 2: Dead code elimination** ✅ — `if(false){A}else{B}`→`B`, `while(false){}`→삭제, logical/nullish 축약
- **Phase 3: Boolean simplification** ✅ — `!!x`→`x`, `x===true`→`x`, `x===false`→`!x`
- **Phase 4: Comma operator** ✅ — `(0,foo)`→`foo`, `(0,1,foo)`→`foo` (N개 선행 리터럴 제거)
- **실측**: three.js 번들 1,149KB → 761KB (**-34%**, --minify)
- **추후**: ES 다운레벨링 mixin도 같은 별도 패스 구조로 마이그레이션 검토
- **참고**: oxc peephole (fold_constants.rs, remove_dead_code.rs), esbuild js_ast_helpers.go

### Semantic Analysis Design (D051-D055)
- 파서에서 구문 컨텍스트 추적, Semantic 패스에서 스코프/심볼
- 스코프: 플랫 배열 + 부모 인덱스. 심볼: D053a (RFC #1634) 이후 11개 필드 (name/scope_id/origin_scope/kind/decl_flags/declaration_span/reference_count/write_count/const_kind/synthetic_kind/synthetic_name) + analyzer 의 별도 `references` ArrayList. `DeclFlags` 는 packed struct(u16) (is_exported/is_default_export/no_side_effects 등). 초기 D053 "최소 5필드 모델"에서 확장됨
- Strict mode는 파서에서 추적 ("use strict" directive + module mode)

### Diagnostic System
- **Diagnostic 구조**: 단일 primary span + 옵션 multi-span labels (예: "previously declared here", "referenced from") + 옵션 help hint + `ZNTCxxxx` 에러 코드 + docs URL. (단, 번들러 CLI 진단 출력은 현재 rich renderer 가 아니라 `[severity] file: message` + `hint:` 평문으로 찍힌다 — `fromBundlerDiagnostic` 어댑터는 호출처가 없는 미사용 코드라 `[ZNTCxxxx]`/docs URL 이 번들 진단에는 붙지 않음. transpile 진단은 rich 경로 사용)
- **Rendering**: `src/rich_diagnostic.zig` + `src/diagnostic_renderer.zig` — 파일 경로, 라인/컬럼, 코드 프레임, ANSI 컬러, help hint. (번들러 진단 제안은 typo-detector 가 없어 "Did you mean" 대신 중립 `hint:` 로 렌더 — #3986. `src/levenshtein.zig` 는 현재 Zig 측에서 호출처가 없는 미사용 유틸이며, JS 측 typo 제안은 `packages/core/src/typo-suggest.ts` 가 독립 구현)
- **Exposure paths**
  - CLI: stderr로 렌더된 텍스트 + exit 1
  - NAPI `transpile()`: `TranspileResult.errors`에 같은 렌더 문자열 (tsc 호환 — 에러 있어도 `code` 반환)
  - NAPI `build()`: `{ errors, warnings }` 구조화 배열 (각 항목 `{ text, location }`)
  - WASM: 같은 렌더 함수를 공유하여 문자열 버퍼로 반환
- **Docs URL**: 각 에러 코드(`ZNTCxxxx`)는 `documents/` Starlight 사이트의 `reference/errors/ZNTCxxxx` 페이지로 연결. 소문자 `zntc` 세그먼트 사용 (deploy된 라우트와 일치)
- **Crash handling**: panic 시 Bun 스타일 crash report — 재현 정보 + GitHub 레포 링크 안내
