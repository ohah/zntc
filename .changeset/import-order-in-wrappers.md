---
"@zntc/core": patch
---

`import()` 나 `require()` 로 불러온 ES 모듈이 import 하는 모듈을 소스에 적힌 순서대로 실행합니다. 이름을 가져오는 import 가 `import './setup'` 보다 먼저 실행되어, 먼저 준비되어야 할 전역 설정이 늦었습니다.
