---
"@zntc/core": patch
---

`import()` 를 한 파일로 묶은 번들과 React Native 번들을 minify 할 때, 다른 모듈이 넘겨주기만 하는 default export 의 변수 이름(`_default$1`)도 줄입니다.
