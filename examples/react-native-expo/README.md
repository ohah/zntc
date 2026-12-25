# Expo 55 / RN 0.83 — ZNTC example

Expo Router 앱의 iOS·Android 번들을 ZNTC 로 만드는 예제.

## 시작

```sh
bun install
bun run build:zntc:core   # 이 저장소의 ZNTC 를 빌드 (처음 한 번)

bun run ios               # 또는 bun run android
```

Expo CLI 의 명령을 그대로 쓴다. `metro.config.js` 의 `withZntc()` 때문에 네이티브 번들만 ZNTC 가 만들고, 웹(`bun run web`)은 Metro 가 만든다. Metro 만 쓰려면 `withZntc()` 를 빼면 된다.

`expo run:ios --configuration Release` 와 `expo export` 도 같은 설정을 쓴다.

## Expo 의 개발 서버 없이

```sh
# Terminal 1: ZNTC dev server (설정은 zntc.config.ts)
bun run start:zntc

# Terminal 2
bun run ios --no-bundler
```

이때는 Expo 의 앱 정보(manifest)가 없으므로 `expo-dev-client` 로는 열 수 없다.

## 키보드 단축키 (`start:zntc`, Metro 호환)

dev server 터미널에서 `r/d/j/i/a/c/?` — `examples/react-native-bare/README.md` 참고.

## 번들 파일만 만들기

```sh
# iOS
bun run bundle:zntc:ios

# Android
bun run bundle:zntc:android
```

## 주의

- Expo Router (`expo-router/entry`) 가 main entry — `index.js` 가 expo-router 를 require.
- `@react-navigation/*` 사용 — react-native-screens 의존성 보존.
- `babel.config.js` 의 플러그인은 Rspack 예제용이다. ZNTC 는 실행하지 않고, Metro 만 쓸 때는 라우트를 찾지 못하게 하므로 빼야 한다.
