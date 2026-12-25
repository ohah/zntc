---
"@zntc/core": minor
"@zntc/react-native": minor
---

`zntc dev --platform=react-native` 의 기본값을 React Native 앱에 맞췄습니다.

- 포트를 정하지 않으면 8081 을 씁니다. 전에는 웹 서버의 12300 을 써서 앱이 접속하지 못했습니다. `run-ios` 와 `run-android` 가 넘기는 `RCT_METRO_PORT` 도 따릅니다.
- `localhost` 가 IPv4 로 열립니다. macOS 에서 IPv6 로만 열려 Android 에뮬레이터가 접속하지 못하던 문제입니다.
- 진입 파일을 생략하면 플랫폼마다 `index.<플랫폼>.js`, `index.js` 를 찾습니다.
- `--rn-platform` 을 생략하면 iOS 를 미리 빌드하지 않고, 앱이 요청한 플랫폼만 빌드합니다. JS API 에서는 `prebuild: false` 입니다.
- 같은 프로젝트의 서버가 이미 떠 있으면 알리고 끝납니다. 다른 프로그램이 쓰는 포트면 오류로 끝납니다.
