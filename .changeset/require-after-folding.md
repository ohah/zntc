---
'@zntc/core': patch
---

`--minify-syntax` 로 상수식을 접은 CommonJS 파일이 `require()` 하는 다른 파일의 내용이 통째로 사라질 수 있던 문제를 고쳤습니다.

`process.env.NODE_ENV === 'development' && …` 같은 식이 있는 파일에서, 상대 파일이 `Object.defineProperty(exports, …)` 로 내보낸 값이 `undefined` 가 되었습니다. Expo SDK 58 과 59 의 릴리스 번들에서 `NavigationContainer` 같은 모듈이 빠져 앱이 시작하지 못했습니다.
