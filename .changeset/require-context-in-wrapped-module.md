---
'@zntc/core': patch
---

`require.context()` 를 쓰는 ES 모듈을 `require()` 로 불러오거나 React Native 용으로 번들하면, 개발용이 아닌 번들에서도 `__zntc_modules is not defined` 로 죽던 문제를 고쳤습니다. Expo Router 의 라우트 목록이 이 모양입니다.
