# RFC: Expo CLI 를 쓰는 앱에서 ZNTC 쓰기

## 1. 결론

**Expo CLI 는 그대로 두고, `metro.config.js` 한 줄로 네이티브 번들만 ZNTC 가 만든다.**

```js
// metro.config.js
const { getDefaultConfig } = require('expo/metro-config');
const { withZntc } = require('@zntc/react-native');

module.exports = withZntc(getDefaultConfig(__dirname));
```

이 파일은 Expo CLI 의 모든 명령이 읽는다. 그래서 명령을 바꾸지 않아도 아래가 모두 ZNTC 번들을 쓴다.

| 사용자가 하는 일 | 안에서 일어나는 일 |
| --- | --- |
| `expo start`, `expo run:ios`, `expo run:android` | 앱이 요청한 번들·소스맵·오류 위치·Fast Refresh 를 ZNTC 가 답한다 |
| Xcode·Gradle 의 릴리스 빌드, EAS Build | `expo export:embed` 가 ZNTC 번들을 앱에 넣는다 |
| `expo export`, `eas update` | ZNTC 번들을 Hermes 바이트코드로 만들어 내보낸다 |

앱 정보(manifest), QR 코드, 개발 메뉴, 터널, 타입 생성, 웹, API 라우트는 지금처럼 Expo 와 Metro 가 맡는다.

**근거 한 줄**: Metro 가 문서로 공개한 설정 세 개만 쓰므로 Expo CLI 를 고치거나 흉내 내지 않는다. 그 세 개는 SDK 55 부터 59(베타)까지 같은 방식으로 동작했다(4장의 "확인한 것").

상태: 1단계(4장)는 이 문서와 함께 구현했다. 확인한 것과 남은 것은 4장의 "확인한 것" 에 있다. **기기와 시뮬레이터에서는 아직 돌려 보지 않았다.**

## 2. Expo CLI 는 번들러를 어떻게 쓰나

이 문서를 읽는 데 필요한 말만 먼저 정리한다.

- **Metro**: React Native 의 기본 번들러. Expo CLI 는 `@expo/metro` 라는 이름으로 묶어 쓴다.
- **그래프**: 시작 파일에서 import 를 따라가며 모은 모듈 목록. Metro 는 이것을 만드는 데 시간을 대부분 쓴다.
- **serializer**: 그래프를 파일 하나로 이어 붙이는 마지막 단계.
- **manifest**: 앱이 개발 서버에서 처음 받는 JSON. 번들 주소와 앱 설정이 들어 있다.
- **dev client**: `expo-dev-client` 를 넣어 직접 빌드한 개발용 앱.

### 2.1 개발

1. `expo start` 가 Metro 를 만들고 그 앞뒤에 Expo 의 처리기를 붙인다(`MetroBundlerDevServer`, `instantiateMetro`). 이때 Metro 는 파일 목록만 훑고 번들은 만들지 않는다.
2. dev client 는 서버 주소에 `HEAD` 로 묻고 이어서 `GET` 으로 manifest 를 받는다. 헤더는 `expo-platform: ios`, `accept: application/expo+json,application/json` 이다(`EXDevLauncherManifestParser`).
3. manifest 의 `launchAsset.url` 로 번들을 요청한다. 예: `/node_modules/expo-router/entry.bundle?platform=ios&dev=true&transform.routerRoot=app…`
4. dev client 없이 직접 빌드한 앱은 `/.expo/.virtual-metro-entry.bundle` 을 요청하고, Expo 가 진짜 시작 파일로 바꾼다.
5. 앱은 `/hot` 웹소켓으로 수정 내용을, `/message` 로 새로고침 명령을 받는다. 오류가 나면 `/symbolicate` 에 스택을 보낸다.

### 2.2 릴리스

- Xcode 와 Gradle 의 빌드 단계가 `expo export:embed` 를 부른다. 결과는 JS 파일, 소스맵, 이미지 폴더다. 바이트코드 변환은 그다음에 Xcode·Gradle 이 직접 한다.
- `eas update` 는 `expo export` 를 부른다. 여기서는 바이트코드까지 만든다. SDK 57 까지는 serializer 가, SDK 58 부터는 CLI 가 변환한다.
- `expo-updates` 를 쓰는 앱은 빌드 중에 이미지 목록을 따로 한 번 더 만든다(`createUpdatesResources`). 이 목록의 파일이 앱에 없으면 실행이 실패한다. 이미지마다 `fileHashes` 값도 있어야 한다.

### 2.3 Expo Router

라우트는 `require.context(process.env.EXPO_ROUTER_APP_ROOT, …)` 로 폴더를 읽어 만든다. 번들러가 할 일은 이 값을 폴더 경로로 바꾸고 목록을 채우는 것뿐이다. 타입 생성, 정적 렌더링, API 라우트, 서버 함수는 웹·서버용 번들이라 네이티브 번들과 별개로 만들어진다.

### 2.4 SDK 별로 확인한 연결 지점

| 연결 지점 | 55 | 56 | 57 | 58 | 59 베타 |
| --- | --- | --- | --- | --- | --- |
| `metro.config.js` 를 모든 명령이 읽음 | ✅ | ✅ | ✅ | ✅ | ✅ |
| 사용자 `resolver.resolveRequest` 가 Expo 것보다 먼저 불림 | ✅ | ✅ | ✅ | ✅ | ✅ |
| `serializer.customSerializer` 가 최종 결과를 정함 | ✅ | ✅ | ✅ | ✅ | ✅ |
| 사용자 `server.enhanceMiddleware` 를 이어 붙임 | ✅ | ✅ | ✅ | ✅ | ✅ |
| Xcode 의 `CLI_PATH`, Gradle 의 `cliFile` | ✅ | ✅ | ✅ | ✅ | ✅ |
| iOS·Android 번들러를 고르는 공식 설정 | ❌ | ❌ | ❌ | ❌ | ❌ |

마지막 줄이 이 문서가 필요한 이유다. 앱 설정의 `web.bundler` 는 `metro` 와 `webpack` 만 받고, 네이티브에는 다른 번들러를 넣을 자리가 없다. `EXPO_OVERRIDE_METRO_CONFIG` 는 설정 파일 위치만 바꾸며 소스에 "내부용이며 불안정" 이라고 적혀 있다.

## 3. 다른 도구와 가능한 방법 비교

### 3.1 다른 도구는 어떻게 했나 (배포된 패키지의 소스를 읽음)

| 도구 | 방법 | 되는 것 | 안 되는 것 |
| --- | --- | --- | --- |
| **Rollipop** (`@rollipop/expo` 베타) | 앱 설정 플러그인이 로드될 때 Expo CLI 내부 클래스의 함수를 바꿔치기한다. SDK 55~58 만 허용 | `expo start`, `run`, `export`, Updates | 웹, DOM 컴포넌트, API 라우트, 터널. Metro 설정은 무시 |
| **Rattlepack** (알파) | 자체 `start` 명령 + 플러그인이 `CLI_PATH`/`cliFile` 을 바꾼다 | `run --no-bundler` 개발, 네이티브 릴리스 빌드 | dev client, Expo Go, EAS Update, 웹, Linux 빌드. SDK 58 부터 |
| **Re.Pack** | `process.env.EXPO_OS` 를 채우는 플러그인만 있다 | Expo 모듈을 쓰는 일반 RN 앱 | Expo CLI 와 연결 없음 |
| **vxrn / One** | 자체 CLI + 네이티브 프로젝트의 빌드 스크립트를 고치는 플러그인 | One 앱 | 일반 Expo 앱 |

### 3.2 가능한 방법

| 방법 | 동작 범위 | SDK 가 바뀔 때 깨질 위험 | 작업량 |
| --- | --- | --- | --- |
| **(가) `@expo/metro` 를 같은 모양의 가짜로 교체** | 이론상 전부 | 매우 큼. CLI 가 `_config`, `_createModuleId`, 그래프 객체 같은 내부를 수십 곳에서 직접 읽는다 | 매우 큼 |
| **(나) 자체 명령** (`CLI_PATH`/`cliFile`, 자체 manifest) | 릴리스 빌드와 기본 개발. `expo start` 화면·터널·웹·EAS Update 는 직접 다시 만들어야 함 | 작음. React Native 의 공식 설정이다 | 중간. 네이티브 프로젝트도 고쳐야 하고, `expo run:ios --configuration Release` 는 Metro 번들을 한 번 헛되이 만든다 |
| **(다) Expo CLI 내부 바꿔치기** | 넓음 | 큼. 함수 이름과 인자가 공개 규칙이 아니다 | 작음 |
| **(라) Expo 에 정식 연결 지점을 요청** | 전부 | 없음 | 우리가 정할 수 없음 |
| **(마) Metro 의 공개 설정으로 끼어들기 ← 선택** | (다) 와 같고 웹·API 라우트까지 그대로 동작 | 작음. 세 설정 모두 다른 도구(NativeWind, Sentry, Rozenite)도 쓴다 | 작음 |

(마) 의 대가는 Metro 도 함께 켜진다는 것이다. 시작할 때 파일 목록을 훑는 시간이 남는다. 대신 ZNTC 가 하지 못하는 일은 언제든 Metro 가 이어받는다. 이 점이 처음 옮겨 오는 사용자에게 더 중요하다고 보았다.

### 3.3 보통의 Expo 앱에 필요한 최소한

1. dev client 로 여는 개발: manifest → 번들 → Fast Refresh → 오류 위치
2. `export:embed` 로 만드는 릴리스: 같은 라우트, 같은 이미지·폰트, `hermesc` 가 받는 JS, 소스맵
3. `EXPO_PUBLIC_*` 환경 변수, `tsconfig` 의 `paths`, 전역 CSS import

SDK 58 기본 템플릿은 이 셋을 모두 쓴다.

## 4. 만드는 순서

### 1단계 — 끼어들기 (구현함)

`packages/react-native/src/withZntc.ts` 하나다.

| Metro 설정 | 하는 일 |
| --- | --- |
| `resolver.resolveRequest` | 내보내기에서 시작 파일의 import 를 모두 빈 모듈로 답한다. Metro 의 그래프가 모듈 2개로 끝난다 |
| `serializer.customSerializer` | ZNTC 로 번들을 만들고, 그 코드를 **Expo 자신의 serializer** 에 넘겨 포장하게 한다. 포장 형식과 바이트코드 처리가 SDK 마다 다른데, 설치된 SDK 가 알아서 한다 |
| `server.enhanceMiddleware` | `platform=ios`·`android` 인 번들, 소스맵, `/symbolicate` 만 ZNTC 가 답하고 나머지는 Metro 에 넘긴다 |

- 이미지와 폰트는 Expo 가 쓰는 함수로 읽는다. 이름·배율·`fileHashes` 가 같아야 `expo-asset` 과 `expo-updates` 가 파일을 찾는다.
- Fast Refresh 는 `/hot?bundler=zntc` 로 연결한다. 뒤의 표시로 웹(Metro)과 네이티브(ZNTC)를 구분하며 포트는 하나다.
- 라우트 파일을 더하거나 지우면 다시 묶고 앱을 새로고침한다.
- `expo-updates` 의 이미지 목록은 Metro 가 그대로 만든다. 그래서 ZNTC 는 쓰이지 않아 빠진 모듈의 이미지도 앱에 넣는다.
- 모노레포에서는 Expo 가 고른 패키지를 그대로 쓴다. Expo 는 네이티브 모듈과 React context 를 가진 패키지를 한 벌로 고정한다. 이를 따르지 않으면 `expo` 나 `@react-navigation/core` 가 두 벌 들어가 화면이 깨진다.
- 이미지를 등록하는 모듈(`@react-native/assets-registry`)은 항상 한 벌이다. 두 벌이면 `expo-image` 가 이미지를 찾지 못한다.
- Metro 의 `watchFolders` 는 넘기지 않는다. Expo 는 모노레포의 `node_modules` 전체를 여기에 적는데, ZNTC 는 번들에 든 파일을 스스로 지켜본다. 넘기면 수정 한 번이 약 560ms, 넘기지 않으면 45~73ms 였다.

#### 확인한 것

SDK 55 는 이 저장소의 예제로, 56~59(베타)는 Expo 기본 템플릿으로 같은 앱을 Metro 와 ZNTC 로 각각 만들어 비교했다. 화면은 React Native 의 네이티브 쪽을 흉내 낸 Node 프로그램에서 번들을 실제로 실행해, 첫 화면이 그리라고 한 뷰와 글자를 비교한 것이다.

| 항목 | 55 | 56 | 57 | 58 | 59 베타 |
| --- | --- | --- | --- | --- | --- |
| 릴리스(`export:embed`): 이미지·폰트가 Metro 와 바이트까지 같음 | ✅ | ✅ | ✅ | ✅ | ✅ |
| 릴리스: 그 SDK 의 `hermesc` 가 번들을 받음 | ✅ | ✅ | ✅ | ✅ | ✅ |
| 릴리스 첫 화면이 Metro 와 같음 (iOS) | ✅ | ✅ | ✅ | ✅ | ✅ |
| 릴리스 첫 화면이 Metro 와 같음 (Android) | ✅ | ✅ | ✅ | △ | △ |
| 개발(`expo start`): 번들을 받아 오류 없이 첫 화면을 그림 (iOS) | ✅ | ✅ | ✅ | ✅ | ✅ |

△ 는 흉내 낸 네이티브로는 Metro 번들도 맨 바깥 뷰까지만 그려서 그만큼만 비교했다는 뜻이다.

이 비교를 하면서 ZNTC 자체의 오류 아홉 가지를 찾아 고쳤다. 이미지 목록과 `hermesc` 만 볼 때는 모두 통과하던 번들이 실제로는 시작하지 못했다. 그래서 3단계의 비교에는 번들 실행이 꼭 들어가야 한다.

### 2단계 — 빠진 기능 채우기

1. **DOM 컴포넌트**(`'use dom'`). 파일을 웹 화면 컴포넌트로 바꾸고 참조 목록을 넘기면, 웹 번들은 지금도 살아 있는 Metro 가 만든다.
2. **React Compiler**. 앱 파일에만 적용한다. 지금은 적용하지 않는다고 알리고 넘어간다. 성능만 다르고 동작은 같다.
3. 사용자 Babel 플러그인과 NativeWind. 지금은 실행하지 않으므로 NativeWind 를 쓰는 앱은 아직 옮길 수 없다.
4. `EXPO_PUBLIC_*` 를 고치면 다시 시작하지 않고 반영하기.

### 3단계 — 설치와 검증

1. `@zntc/init` 이 Expo 앱을 알아보고 `metro.config.js` 를 고친다.
2. CI 에서 SDK 마다 기본 템플릿을 두 번들러로 만들어 이미지 목록과 **실행한** 첫 화면을 비교한다.
3. 시뮬레이터와 기기에서 dev client, 릴리스, EAS Build, EAS Update 를 확인한다.

### 4단계 — Metro 없이 시작하기

앞 단계가 안정된 뒤에 정한다. 파일 목록을 훑는 시간이 실제로 문제가 되는지 큰 앱에서 먼저 잰다. Expo 에 정식 연결 지점을 제안하는 일도 이때 근거를 들고 한다.

## 5. 위험

| 위험 | 대비 |
| --- | --- |
| Metro 가 `enhanceMiddleware` 를 없앤다. 소스에 "deprecated" 라고 적혀 있다 | Expo CLI 자신도 SDK 59 까지 이것으로 처리기를 묶는다. 없어지면 SDK 59 에 생긴 `unstable_priorityMiddleware` 로 옮긴다 |
| 공개되지 않은 것에 기대는 곳이 있다: `@expo/metro-config` 의 이미지 함수와 `hermesc` 함수, `@expo/cli` 의 패키지 고정 함수, Metro 서버의 `_config`, 노드 소켓의 `server` | 앞의 셋은 다섯 SDK 에 같은 이름으로 있고, 없어지면 "모듈을 찾을 수 없다" 는 오류로 멈춘다. 새 SDK 가 나오면 3단계의 비교를 먼저 돌린다 |
| 해석 규칙이 Metro 와 달라 다른 파일을 고른다 | 앱의 `resolver` 설정을 그대로 넘긴다. 3단계의 비교로 지킨다 |
| Hermes 바이트코드가 Metro 보다 크다. SDK 55 예제에서 iOS 19%, Android 32% (JS 파일은 9~15% 작다). 모듈마다 초기화 함수와 확인하는 코드가 붙어 함수 수가 늘어난 것으로 보인다 | 원인을 재서 따로 줄인다. 1단계를 막지는 않는다 |
| 사용자의 Babel·Metro 확장이 조용히 빠진다 | 문서에 적고, `'use dom'` 처럼 앱이 깨지는 것은 빌드 오류로 알린다 |

## 6. 하지 않기로 한 것

- **웹과 서버 번들**: Metro 가 계속 만든다. `expo export --platform web`, API 라우트, 정적 렌더링이 그대로 동작한다.
- **React Server Components 와 서버 함수**: 켜져 있으면 `withZntc` 는 알리고 아무 일도 하지 않는다. 번들러와 서버가 맞물려 있어 1단계의 방법으로 나눌 수 없다.
- **Expo Go 전용 처리**: 같은 manifest 를 쓰므로 동작할 수 있지만 확인 대상에 넣지 않았다.
- **라우트별 코드 분할**(`asyncRoutes`): 네이티브에서는 번들 하나로 만든다.
- **자체 manifest 서버**: Expo CLI 가 만드는 것을 쓴다.
