# Project Structure

```
src/
  main.zig                  # CLI 엔트리포인트 (zntc 커맨드, zntc.config.json 자동 로드)
  root.zig                  # 라이브러리 엔트리포인트 (모든 모듈 re-export)
  transpile.zig             # 트랜스파일 파이프라인 통합 (파일/stdin → JS 출력)
  diagnostic.zig            # 진단 (ParseError, SemanticError 통합, multi-span label)
  diagnostic_renderer.zig   # rich diagnostic 렌더러 (코드 프레임, ANSI, multi-span)
  rich_diagnostic.zig       # 렌더링 기반 구조 (SourceInfo, RenderOptions)
  error_codes.zig           # ZNTCxxxx 에러 코드 + docs URL 매핑
  ansi.zig                  # ANSI 컬러 유틸
  levenshtein.zig           # "did you mean?" 제안
  string_escape.zig         # 공용 문자열 escape 유틸
  crash_handler.zig         # panic handler (Bun 스타일 crash report)
  debug_category.zig        # 컴파일러와 번들러가 공유하는 로그 범주
  debug_log.zig             # 호스트의 디버그 설정과 출력
  config.zig                # 설정 구조 (CompilerOptions, ResolverOptions, BundlerOptions)
  config_test.zig           # 설정 로딩 테스트
  config_options_dto_test.zig  # Zig DTO ↔ TS BuildOptions 필드 sync 검증
  tsconfig_merge.zig        # tsconfig.json extends/머지 로직
  profile.zig               # --profile / phaseDurations 측정 (cold/HMR 진단)
  bench.zig                 # 내부 마이크로벤치 진입점
  mimalloc.zig              # mimalloc 바인딩 (릴리즈 빌드 backing allocator)
  runtime_helper_modules.zig  # __esm/__commonJS/__export 등 헬퍼 가상 모듈 정의
  runtime_helper_names.zig    # 헬퍼 식별자 매핑
  test_arena.zig            # 테스트 Arena 헬퍼
  test_fixtures.zig         # fixtures/transform 입력을 변환해 기대 출력 파일과 비교
  test_regression.zig       # 예전에 고친 파서·코드젠 버그의 회귀 테스트
  fixtures/                 # Zig 단위 테스트 입력 자료 (transform 등)
  app/                      # zntc.app builder (Vite 대체 진입 — entry HTML/CSS/asset)
    mod.zig                 #   builder 엔트리
    build.zig               #   HTML 진입 그래프 + asset emit
    html.zig                #   HTML 자산 참조 탐색과 속성별 URL 치환
    env.zig                 #   네이티브 파일 읽기와 셸 조회 어댑터
    env/load.zig            #   주입된 읽기·조회 함수로 환경 값 구성
    env/policy.zig          #   파일 순서, 파싱, 노출 범위, 기본 URL, define 생성
  lexer/                    # Phase 1: 렉서 ✅
    mod.zig                 #   렉서 엔트리 + re-export
    token.zig               #   토큰 종류(Kind enum 142개), Span, Token, 키워드 맵
    scanner.zig             #   스캔 로직 (모든 토큰 타입 처리)
    unicode.zig             #   유니코드 식별자 (UTF-8 디코딩, ID_Start/ID_Continue)
  parser/                   # Phase 2: 파서 ✅
    mod.zig                 #   파서 엔트리 + re-export
    parser.zig              #   파서 메인 로직
    ast.zig                 #   AST 노드 정의 (~200개 Tag, 24B 고정)
    ast_walk.zig            #   variant-typed AST walker (Reference flags, identity)
    expression.zig          #   표현식 파싱 (precedence climbing, cover grammar)
    statement.zig           #   문 파싱 (if/for/while/switch 등)
    declaration.zig         #   선언 파싱 (function/class/const 등)
    binding.zig             #   바인딩 패턴 (destructuring, rest, default)
    object.zig              #   객체/클래스 멤버 파싱
    jsx.zig                 #   JSX 파싱 (element, fragment, attributes)
    module.zig              #   import/export 파싱
    ts.zig                  #   TypeScript 타입 어노테이션 파싱
    flow.zig                #   Flow 타입 어노테이션 파싱 (TIER 1+2+3, Metro 검증)
    scan_results.zig        #   파싱 부산물 (binding/import scan 결과 캐시)
  semantic/                 # 의미 분석 ✅
    mod.zig                 #   의미 분석 엔트리 + re-export
    analyzer.zig            #   의미 분석기 (스코프/심볼/Reference flags)
    checker.zig             #   검증 (엄격 모드, 예약어, 중복 선언)
    scope.zig               #   스코프 체인 (플랫 배열 + 부모 인덱스)
    symbol.zig              #   심볼 테이블 (이름, 종류, 플래그, 참조 수)
  transformer/              # Phase 3: 트랜스포머 ✅ + ES 다운레벨링 ✅
    mod.zig                 #   트랜스포머 엔트리 + re-export
    transformer.zig         #   Visitor 기반 순회 + AST 변환 (core dispatch)
    transformer/            #   transformer 서브 모듈 (delegation 패턴)
      refresh.zig           #     React Fast Refresh ($RefreshReg$/$RefreshSig$)
      class_decorator.zig   #     class 변환 + experimental decorators
      worklet.zig           #     react-native-reanimated worklet 추출
    plugins/                #   trampoline AST 플러그인 (Zig builtin)
      builtin.zig           #     기본 셋업
      worklet.zig           #     worklet plugin entry
    ast_plugin.zig          #   AST 플러그인 트램폴린 디스패처
    plugin_state.zig        #   플러그인 공유 상태/심볼 매니저
    runtime_helper_imports.zig  # 헬퍼 import 자동 주입
    compat.zig              #   엔진 타겟 호환성 매핑 (chrome/safari/node feature-level)
    jsx_lowering.zig        #   JSX lowering (classic/automatic/automatic-dev)
    regex_lower.zig         #   RegExp 다운레벨링 (named groups, dotAll, sticky 등)
    unicode_escape_lower.zig  # 식별자/문자열 \u{...} 다운레벨
    es2025_using.zig        #   ES2025 다운레벨링 (using/await using)
    es2024.zig              #   ES2024 다운레벨링
    es2022.zig              #   ES2022 다운레벨링 (class static block, this 치환)
    es2022_tla.zig          #   Top-level await 다운레벨
    es2021.zig              #   ES2021 다운레벨링 (??=, ||=, &&=)
    es2020.zig              #   ES2020 다운레벨링 (??, ?.)
    es2019.zig              #   ES2019 다운레벨링 (optional catch binding)
    es2018.zig              #   ES2018 다운레벨링 (object spread)
    es2018_for_await.zig    #   for-await-of → 상태 머신
    es2017.zig              #   ES2017 다운레벨링 (async/await → generator)
    es2016.zig              #   ES2016 다운레벨링 (**)
    es2015.zig              #   ES2015 엔트리 (기능별 모듈 re-export)
    es2015_template.zig     #   template literal → string concat
    es2015_shorthand.zig    #   shorthand property → full form
    es2015_computed.zig     #   computed property → sequence expression
    es2015_params.zig       #   default/rest params → body 삽입
    es2015_spread.zig       #   spread → .apply() / [].concat()
    es2015_arrow.zig        #   arrow function → function expression
    es2015_for_of.zig       #   for-of → index-based for loop
    es2015_destructuring.zig #  destructuring → 개별 변수/assignment
    es2015_block_scoping.zig #  let/const → var
    es2015_class.zig        #   class → function + prototype
    es2015_generator.zig    #   generator → 상태 머신 (__generator)
    es2015_object_methods.zig  # 메서드 단축 → function expression
    es_helpers.zig          #   다운레벨링 헬퍼 유틸
    minify.zig              #   AST 미니파이어 (별도 패스, new_ast in-place 수정)
  codegen/                  # Phase 4: 코드 생성 ✅
    mod.zig                 #   코드젠 엔트리 + re-export
    codegen.zig             #   코드 생성 (formatting, minify, indentation)
    sourcemap.zig           #   V3 소스맵 생성 (VLQ 인코딩, lazy build)
    mangler.zig             #   식별자 축약 (번들러 심볼 데이터 활용)
    private_mangler.zig     #   private field/method 축약
    unified_mangler.zig     #   통합 mangler 엔트리
    function_map.zig        #   sourcemap names + function range 매핑
    codegen_test/           #   코드젠 테스트 (분리 모음)
      helpers.zig           #     공용 헬퍼 (TestResult, e2e*, SourceMapTestResult)
      basic.zig             #     기본 codegen 출력
      features.zig          #     E2E 기능 (class, arrow, async, destructuring 등)
      cjs_importmeta.zig    #     CJS 포맷 + import.meta
      es_downlevel.zig      #     ES 버전별 다운레벨링
      minify_sourcemap.zig  #     minify + source map
      flow.zig              #     Flow 타입 스트리핑
      engine_jsx.zig        #     엔진 타겟 + JSX 런타임
      private_jsx_advanced.zig #  private method, JSX auto, ES2025
      class_expr_anonymize.zig # 미참조 class expression 익명화
      decorator.zig         #     Stage 3 decorator
      function_map.zig      #     sourcemap names 보존
      import_attributes.zig #     ES2024 with {...}
      skip_nodes_blank.zig  #     skip-node 빈 블록 처리
  bundler/                  # 번들러
    mod.zig                 #   외부에 노출하는 Zig API와 테스트 등록
    composition.zig         #   호스트별 파일시스템·플러그인·캐시 연결
    domain/                 #   컴파일 규칙과 상태
      dependency/           #     경로 해석, package.json, 의존성 스캔
        input_set.zig       #       해석 과정에서 읽은 경로의 소유권과 중복 제거
      graph/                #     모듈 그래프, 파싱·변환, 런타임 폴리필
      symbol/               #     심볼, 내보내기 식별자, 바인딩
      analysis/             #     문장 정보, 순수성, 도달성과 소유권 검사
      linking/              #     링킹, 이름 할당, 스코프 호이스팅
      tree_shaking/         #     참조 추적과 불필요한 코드 제거
      chunk/                #     청크 분할, 청크 간 내보내기
      emission/             #     JS·CSS 생성, 출력 파일과 소스맵 관리
        runtime/            #       런타임 헬퍼와 래퍼 생성
      federation/           #     Module Federation 계약·매니페스트
      cache/                #     캐시 키, 모듈 직렬화, 컴파일 결과
    application/            #   빌드 실행과 결과 전달
      build.zig             #     일반 빌드와 옵션·결과 수명
      phases.zig            #     탐색·링크·분석·출력 준비 순서
      worker.zig            #     Worker 하위 그래프와 결과 수집
      inputs.zig            #     감시·재빌드·덮어쓰기 보호에 쓸 입력 수집
      incremental.zig       #     CLI·N-API·개발 서버 공통 증분 세션과 전달 상태
      watch.zig             #     감시 빌드의 진행 순서와 감시할 입력 결정
      report.zig            #     빌드 오류의 문구와 형식
      lifecycle.zig         #     플러그인 시작·종료
      publication.zig       #     진단 확인과 산출물 전달
    ports/                  #   호스트와 코어가 공유하는 계약
      inputs.zig            #     해석기와 하위 빌드의 입력 제공자
      runtime.zig           #     병렬도, 환경 설정과 진단 전달 규약
      filesystem.zig        #     읽기·경로 해석·파일 정보 조회
      plugin.zig            #     플러그인 훅과 호출 규약
      module_cache.zig      #     모듈 캐시 읽기와 저장
      diagnostic.zig        #     그래프보다 오래 유지되는 진단 정보
      output.zig            #     출력 파일·자산·소스맵 전달 형식
    adapters/               #   호스트 기능 구현
      runtime.zig           #     호스트 CPU 수, 환경 플래그, 진단 출력
      symbol_reports.zig    #     심볼 검사 결과를 stderr에 출력
      filesystem/           #     Native 파일시스템과 WASM 가상 파일시스템
      cache/                #     디스크 캐시와 모듈 저장소
      plugin/               #     내장 플러그인 생성
      output/               #     디스크 경로 충돌 검사와 파일 쓰기
    tests/                  #   포트 계약, 모듈 단위 테스트, 공통 도구
      scenarios/            #     번들링 통합 시나리오
  server/                   # Phase 6b: 개발 서버 + HMR ✅
    mod.zig                 #   서버 엔트리 + re-export
    dev_server.zig          #   HTTP + WebSocket 서버 (HMR, Fast Refresh, SSE, Control API)
    access.zig              #   개발 서버의 접근 규칙 (Host·Origin 확인, 제공하지 않는 파일)
    dev_watch.zig           #   감시 빌드의 개발 서버 쪽 (페이지에 HMR·오류 전달, 독립 CSS 교체)
    change_feed.zig         #   OS 이벤트를 내용이 바뀐 파일 묶음으로 변환 (N-API)
    file_watcher.zig        #   파일 변경 감지 (watch/serve, watchFolders 지원)
    watch_scan.zig          #   CLI·N-API 감시 폴더 순회, glob 필터 및 출력 제외
    tracked_file_set.zig    #   감시 대상 파일 추적 (StringHashMap 기반)
    mime.zig                #   MIME 타입 매핑
  regexp/                   # RegExp 검증 ✅
    mod.zig                 #   RegExp 엔트리 + re-export
    parser.zig              #   RegExp 패턴 파서 (comptime 모드 분리)
    ast.zig                 #   RegExp AST
    flags.zig               #   플래그 처리 (g, i, m, u, v, d, s)
    unicode_property.zig    #   유니코드 프로퍼티 (\p{Letter} 등)
    diagnostics.zig         #   RegExp 에러 메시지
  test262/                  # Test262 러너
    mod.zig                 #   Test262 엔트리
    runner.zig              #   메타데이터 파서 + 테스트 실행기
    main.zig                #   `zig build test262-run` 진입점
  util/                     # 공용 유틸
    mod.zig                 #   엔트리
    wyhash.zig              #   wyhash 해시 (콘텐츠 해시 / mangler)
    url_path.zig            #   파일 이름과 URL 경로 사이의 퍼센트 인코딩

packages/
  core/                     # @zntc/core — C NAPI .node addon + Node CLI + lightningcss
    bin/                    #   `zntc` CLI 엔트리 (zntc.mjs) — dev/preview/build app 시 @zntc/web 을 lazy import
    src/                    #   napi_entry.zig + JS 사이드 (config-loader/load-env/workspace 등)
    index.ts                #   JS API (init/transpile/build) — NAPI .node 로드 + 옵션 검증
    dist/                   #   bun build 산출물 (배포용)
  web/                      # @zntc/web — dev server / postcss·sass / HMR overlay (#2539)
    runtime/                #   APP_DEV_HMR_CLIENT (브라우저 inject 용)
    src/                    #   inject / dev-controller / style/ (postcss · sass · css-modules · css-parser · loader)
    dist/                   #   zntc self-build (server 가 inline)
  server/                   # @zntc/server — private (npm 미공개, web/RN 공통 protocol/watcher/HMR)
    src/                    #   protocol (HMR_MSG / 상수) / ws-frame (RFC 6455) / watcher (web 재노출, 프로덕션 CLI 는 zntc.mjs 가 node:fs watch 인라인) / hmr-channel
    dist/                   #   zntc self-build — web 의 dist 에 자동 inline
  wasm/                     # @zntc/wasm — WASM 빌드 (브라우저 playground, Deno/Workers)
    src/wasm_entry.zig      #   transpile only WASM 진입
    src/wasm_bundler_entry.zig  # 번들러 포함 WASM 진입 (wasm32-wasi, single-threaded)
  shared/                   # core/wasm 공유 타입 (TranspileOptions, Target, compat-engines)
  @zntc/vite-plugin/          # Vite 플러그인 (esbuild transform → ZNTC 교체, @zntc/core 만 사용)

tests/
  test262/                  # TC39 공식 Test262 (서브모듈, 50,504건)
  integration/              # Bun 기반 CLI/NAPI 통합 테스트 (60+ 스위트)
    tests/
      tsc/                  #   TypeScript 컴파일러 테스트케이스 포팅 (36개, ES 다운레벨/decorator/enum 등)
      fixtures/             #   round1/2/4 회귀, RN, RSC, AST 보존 등 fixture
      __snapshots__/        #   bun snapshot
  e2e/                      # Playwright E2E 테스트 (dev server, browser, sourcemap, vite/zntc builder)
  benchmark/                # 스모크 테스트 + 벤치마크
    smoke.ts                #   144 케이스 패키지 빌드+실행 검증 (vs esbuild/rolldown/rspack)
    bundle-perf.ts          #   번들 perf 회귀 가드 (small/medium/large × median 비교)
    bench.ts / pipeline.ts  #   합성 벤치 (200 모듈, 단계별 시간)
    napi-bench.ts           #   NAPI 콜백 hot-path 벤치 (#1891)
    minify-bench.ts / size-gap.ts / tree-shake-size.ts  # 사이즈/미니파이 비교
    mangler-property.ts     #   property mangler 안정성 fuzz
    transpile-conformance.ts #  TS strip + 다운레벨 정합성
    extract-esbuild-tests.ts #  esbuild 회귀 케이스 임포트
    smoke-diagnostics.test.ts # 스모크 결과 회귀 어서션
    baselines/              #   특수 목적 baseline JSON (예: mangler-property)

references/                 # 레퍼런스 프로젝트 (.gitignore, 로컬만)
  bun/                      #   Zig — 파서/렉서/SIMD 참고
  esbuild/                  #   Go — 번들러 아키텍처/모듈 해석/설정 참고
  oxc/                      #   Rust — 트랜스포머/isolated declarations/파서 참고
  swc/                      #   Rust — 전체 기능/Flow 참고
  hermes/                   #   C++ — Flow 파서 임베딩 소스
  metro/                    #   JS — React Native 번들러/Metro 호환 참고
  rolldown/                 #   Rust — Rollup 호환 번들러/Vite 통합 참고
  vite/                     #   JS — 개발 서버/HMR/플러그인 API 참고
  babel/                    #   JS — 플러그인 시스템/스펙 추종 참고
  typescript/               #   TS — 공식 컴파일러, 다운레벨링/decorator 테스트케이스 참고

vendor/
  mimalloc/                 # mimalloc backing allocator (release 빌드)
  node-api-headers/         # NAPI v8 헤더

scripts/                    # 보조 스크립트 (release/audit/sync 등)
documents/                  # Vite/Tailwind 데모 (Vite 7 pin)
tools/                      # 개발 도구
```

## Build Steps (build.zig)

| Step | 설명 |
|------|------|
| `zig build` | `zntc` CLI + 정적 라이브러리 빌드 |
| `zig build run -- <args>` | CLI 직접 실행 |
| `zig build test` | 모든 모듈 유닛 테스트 |
| `zig build test262` | Test262 러너 자체 테스트 |
| `zig build test262-run` | Test262 50,504건 실행 (pass-rate 측정) |
| `zig build napi` | `@zntc/core` 용 NAPI .node 빌드 (`zig-out/lib/zntc.node`) |
| `zig build wasm` | `@zntc/wasm` transpile-only WASM |
| `zig build wasm-bundler` | bundler 포함 WASM (wasm32-wasi, single-threaded) |
| `zig build schema` | `BuildOptions` JSON 스키마 자동 생성 |
| `zig build bench-callback` | NAPI 콜백 hot-path 마이크로벤치 (#1891) |
