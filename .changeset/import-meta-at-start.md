---
'@zntc/core': patch
'@zntc/wasm': patch
---

ESM이 아닌 출력에서 `import.meta.hot.accept()`처럼 `import.meta`로 시작하는 문장이 문법 오류가 되던 문제와, `() => import.meta`가 `undefined`를 돌려주던 문제를 고쳤습니다. React Native 번들은 이런 파일이 하나만 있어도 실행되지 않았습니다.
