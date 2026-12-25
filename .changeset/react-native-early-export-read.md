---
'@zntc/core': patch
---

React Native 번들에서 아직 불러오는 중인 모듈의 `export` 를 읽으면 오류를 내지 않고 Metro 처럼 `undefined` 를 돌려줍니다.

React Native 의 `fetch` 모듈이 자기 자신을 이렇게 읽기 때문에, 앱이 `ReferenceError: fetch is not defined - temporal dead zone` 으로 시작하지 못할 수 있었습니다. 다른 플랫폼에서는 전처럼 표준대로 오류를 냅니다.
