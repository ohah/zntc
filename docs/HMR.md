# ZNTC Dev Server & HMR Design

Dev 서버 + Hot Module Replacement 상세 설계 문서.

## 의사결정

### D056. HTTP 서버: `std.http.Server` (Zig 표준 라이브러리)
- Bun은 uWebSockets(C++) 사용하지만, Bun.serve()가 프로덕션 서버를 겸하기 때문
- ZNTC dev server는 로컬 개발 전용 (동시 접속 1-2개) → std.http.Server로 충분
- 외부 C/C++ 의존성 없음, WASM 빌드 영향 없음
- 나중에 성능 병목 시 uWebSockets로 교체 가능 (인터페이스 동일하게 설계)

### D057. HMR API: `import.meta.hot` 기본 + `module.hot` 어댑터
- 웹 타겟: `import.meta.hot` (Vite 호환, ESM 네이티브)
- RN 타겟: `module.hot` (Metro 호환, RN 내장 HMRClient 재사용)
- 내부 HMR 엔진은 하나, API 표면만 다름
- Rolldown 계열도 동일 방식: `import.meta.hot` 기본 + metro-runtime HMRClient 교체 플러그인

### D058. HMR 프로토콜: Vite 호환 + Metro 어댑터
- 웹: Vite HMR 프로토콜 (WebSocket JSON 메시지)
- RN: Metro HMR 프로토콜 (`update-start` → `update` → `update-done`)
- 자체 프로토콜 방식은 RN 업데이트마다 호환성 검증 필요 → Metro 호환이 유지보수 비용 낮음

### D059. 동시성: `std.Thread.spawn` per-connection
- esbuild goroutine과 유사
- dev server 전용이라 OS 스레드 10-20개면 충분
- WS 클라이언트 목록: mutex 보호 고정 배열 (Metro와 동일 패턴)

### D060. import.meta.hot: 모듈 래핑 dev 번들 방식 (A안 채택)
- dev 모드에서 각 모듈을 함수로 감싸고 레지스트리에 등록
- 변경 시 해당 모듈 함수만 재실행 (full-reload 대신)
- 바뀐 모듈이 변경을 받지 않으면(`accept`) import 하는 모듈로 올라가며 받는 모듈을 찾고, 지나온 모듈도 다시
  실행한다. 받는 모듈이 없는 길이 있으면 full-reload 한다. 갱신 코드가 import 관계를 함께 알려 주며, 간선이
  2000개를 넘으면 거기서 끊어 full-reload 한다.
- 갱신 코드는 번들과 따로 평가되므로 번들의 변수를 볼 수 없다. 웹 번들은 module script이고,
  React Native에서는 편집 뒤에 변수 번호가 달라진다. 그래서 dev 코드는 다른 모듈의 값을 레지스트리로만 읽는다.
  - ES 모듈: 그 모듈의 exports 객체 (`(0,$_12.name)`). 갱신 코드는 쓰는 객체를 맨 앞에서 선언한다.
    `--splitting --lazy`에서는 `__zntc_modules["id"].exports`를 바로 읽는다.
    React Native 번들에서는 모듈마다 함수가 따로 있고, 그 맨 앞에서 쓰는 객체를 번호로 받는다(`__zntc_make_hot.scope`).
    Hermes는 함수를 처음 부를 때 컴파일하는데, 그 시간이 둘레에 보이는 변수의 수에 비례하기 때문이다.
  - 모듈을 시작하는 호출: `__zntc_run(12)`, CommonJS 모듈이면 `__zntc_fn(12)()`. `--splitting --lazy`에서는
    `__zntc_modules["id"].fn()`이다.
  - 12는 모듈의 번호다(`Module.dev_number`). 한 감시 세션에서 경로마다 하나이고 다시 쓰지 않는다. 앞선 빌드의 코드를
    다시 쓰고 비교하기 때문이다. 번호는 그 번들 안에서만 통한다. 서버를 다시 띄우면 달라지므로, 갱신 코드는 자기가 쓰는
    번호와 모듈 ID의 표를 가지고 온다.
  - `import()`: 호출할 때 레지스트리에서 대상을 찾아 실행하고 그 exports 객체를 준다. 한 파일로 만드는 dev 번들에는
    따로 불러올 파일이 없다. `--splitting --lazy`에서는 청크를 불러온다.
- 새로 import한 파일의 모듈은 갱신에 함께 담긴다. 한 번도 실행된 적이 없으므로 등록만 하고, import하는 쪽이 처음
  쓸 때 실행한다. 갱신의 모듈을 모두 등록한 뒤에 서로의 exports 객체를 찾는다(`__zntc_make_hot.link`).
  stylesheet, 설정 파일, polyfill처럼 갱신으로 따라잡을 수 없는 입력이 바뀌면 full-reload 한다.
- 모듈이 다시 등록돼도 exports 객체는 처음 만든 것을 계속 쓰고, 그 getter가 가장 새 코드의 값을 읽는다. 먼저 실행된
  코드도 새 값과 새 이름을 보고, 없어진 이름은 사라진다. CommonJS를 `export *` 하는 모듈의 이름은 실행된 뒤에야
  정해지므로, 실행될 때마다 다시 맞춘다(`__zntc_make_hot.show`).
- `export *`가 있는 모듈은 다시 내보내는 이름이 바뀌면 글자가 그대로여도 새로 만들어 갱신에 넣는다.
- emitter에 dev 모드 추가, 프로덕션 빌드(scope hoisting)는 그대로 유지
- B안(언번들 ESM, Vite 방식) 배제: dev/prod 동작 차이로 인한 버그 위험
- C안(API 스텁 + full-reload) 배제: 실질적 가치 없음

## HMR API 비교
```
┌─────────────┬─────────────────────┬─────────────────────────────┐
│ 번들러       │ HMR API             │ 이유                         │
├─────────────┼─────────────────────┼─────────────────────────────┤
│ Webpack 5   │ module.hot          │ CJS 레거시                   │
│ Rspack      │ module.hot          │ Webpack 호환                 │
│ Turbopack   │ module.hot          │ Webpack 호환 (Next.js)       │
│ Vite        │ import.meta.hot     │ ESM 네이티브                 │
│ Rolldown    │ import.meta.hot     │ Vite 호환                    │
│ Metro       │ module.hot (커스텀)  │ CJS + RN 내장 HMRClient     │
│ ZNTC (결정)  │ import.meta.hot 기본 │ Vite 호환 + RN module.hot   │
└─────────────┴─────────────────────┴─────────────────────────────┘
```

## 구현 순서 (✅ 전체 완료)
```
기반 인프라:
  1. ✅ HTTP 정적 서버 (std.http.Server) — PR #260
  2. ✅ 번들 서빙 (on-the-fly 번들링) — PR #261
  3. ✅ WebSocket 서버 (RFC 6455) — PR #262
  4. ✅ Live Reload (thread-per-connection + watch → full-reload) — PR #263
  5. ✅ 모듈 그래프 전체 파일 감시 — PR #266

즉시 가치:
  6. ✅ 에러 오버레이 — PR #267
  7. ✅ 소스맵 서빙 — PR #272
  8. ✅ SPA 폴백 — PR #269

핵심 HMR:
  9. ✅ import.meta.hot API — PR #270, #271
  10. ✅ React Fast Refresh — PR #273, #274
  11. ✅ CSS 핫 리로드 — PR #275
```

## 에러 오버레이

`zntc dev`는 브라우저 개발 클라이언트를 HTML에 주입해 빌드 에러와 런타임 에러를
전체 화면 오버레이로 표시한다. 오버레이는 앱 CSS와 충돌하지 않도록 Shadow DOM 안에
렌더링되며, 배경 클릭으로 닫히지 않는다. 사용자가 명시적으로 닫을 때는 `x` 버튼을
누른다.

지원 범위:
- 초기 번들 실패와 watch rebuild 실패는 HMR WebSocket의 `error` payload로 전송된다.
- 빌드가 다시 성공하면 `clear-error`를 전송해 기존 오버레이를 제거한다.
- 런타임 `error`와 `unhandledrejection`은 브라우저 클라이언트가 직접 잡아
  `Runtime Error` 오버레이로 표시한다.
- 런타임 stack trace는 dev bundle의 `sourceMappingURL`을 따라 source map을 읽고,
  가능한 경우 `/bundle.js` 위치를 원본 `main.ts:line:column` 위치로 매핑해 보여준다.

구현상 Zig dev server는 Vite처럼 원본 ESM 모듈을 각각 서빙하지 않고, `/bundle.js`
단일 dev bundle을 module script로 로드한다. 따라서 DevTools 콘솔처럼 원본 위치를
보여주려면 오버레이 클라이언트가 source map을 직접 적용해야 한다.

## 아키텍처
```
브라우저/RN 앱
    │
    ├─ HTTP GET /bundle.js ──→ ZNTC Dev Server ──→ on-the-fly 번들링 ──→ 응답
    │
    └─ WebSocket /__hmr ─────→ HMR 채널
                                  │
         파일 변경 감지 (watch) ──→ 모듈 그래프 diff
                                  │
                                  ├─ 변경 모듈만 재빌드
                                  ├─ HMR 업데이트 메시지 전송
                                  └─ 클라이언트: accept → 모듈 재실행 → React Refresh
```

## 참고 프로젝트
- **Rolldown**: `references/rolldown/` — Rolldown DevEngine, `import.meta.hot`
- **Metro**: `references/metro/packages/metro-runtime/` — `module.hot`, Metro HMR 프로토콜
- **Vite**: `references/vite/packages/vite/src/client/` — `import.meta.hot`, Vite HMR 프로토콜
- **esbuild**: `--serve` 모드 — 최소 구현 참고

## HMR Profiling

HMR rebuild 의 각 phase 소요시간은 `WatchRebuildEvent.phaseDurations` 에 노출된다.
`ZNTC_PROFILE=hmr` 활성 시 sub-phase breakdown 수집 가능.

자세한 내용: [`docs/DEBUG.md`](./DEBUG.md) § 4 HMR Profile.

기본 측정 항목 (항상):
- `detect` / `graph` / `link` / `shake` / `emit` / `delta` / `total`

Sub-phase (profile 활성 시):
- 파이프라인: `scan` / `parse` / `resolve` / `semantic` / `transform` / `codegen` / `metadata`
- Graph 내부: `graphBuild` / `graphWorker` / `graphDiscover` (BFS 스캔) / `graphFinalize` (DFS+승격)
- Emit 내부: `emitPolyfill` / `emitRefresh` / `emitOutput` / `emitMetafile` / `emitCss`
- emit_output 내부: `emitPrelude` / `emitModulePass` / `emitConcat` / `emitSourcemapFinalize`

```ts
watch({
  entryPoints: ["src/index.ts"],
  profile: ["hmr"],
  onRebuild: (event) => {
    const pd = event.phaseDurations!;
    console.log(`total=${pd.total}ms emit=${pd.emit}ms transform=${pd.transform}ms`);
  },
});
```
