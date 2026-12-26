---
'@zntc/core': patch
---

`require()` 나 `import()` 로 불러오는 ES 모듈과 React Native 의 모듈에서도 아무도 읽지 않는 함수와 변수, 그리고 그런 코드만 읽는 파일을 번들에서 뺍니다. 그래서 `if (__DEV__)` 안에서만 쓰는 파일이 릴리스 번들에 남지 않습니다.
