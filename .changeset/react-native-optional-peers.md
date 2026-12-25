---
"@zntc/react-native": minor
---

`@zntc/react-native` 를 설치해도 React Native 가 한 벌 더 깔리지 않습니다. `react-native` 0.83 이 선택 의존성에 있어서, 다른 버전을 쓰는 앱에는 React Native 와 Metro 가 하나씩 더(약 130MB) 설치됐습니다. 이제 `react-native`, `@react-native/babel-preset`, `@react-native/babel-plugin-codegen`, `@react-native/js-polyfills`, `metro-resolver`, `@babel/core` 는 앱에 있는 것을 쓰는 선택적 peer 의존성입니다.

pnpm 처럼 패키지를 격리해서 설치하는 React Native 0.89 앱에서 `console` 과 오류 처리 폴리필이 번들에서 빠지던 문제도 고쳤습니다.
