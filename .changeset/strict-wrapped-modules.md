---
'@zntc/core': patch
---

`iife` 와 `cjs` 로 나눈 청크에서도 `require()` 로 불러오는 ES 모듈이 strict 로 실행됩니다. 전에는 strict 가 아닌 파일과 같은 청크에 있으면 `this` 가 전역 객체였습니다. React Native 번들에서는 함수마다 붙던 `"use strict"` 가 모듈마다 하나로 줄어 번들이 작아집니다.
