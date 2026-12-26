---
"@zntc/core": patch
---

`import()` 를 한 파일로 묶을 때, 함수와 상수만 선언하는 모듈은 감싸지 않습니다. 그런 모듈은 불러오기 전에 실행할 것이 없으므로 번들의 최상위에 놓고, 그 모듈이 import 하는 모듈은 그 모듈을 import 하는 쪽이 같은 순서로 시작합니다. `lodash-es`·`date-fns`·`d3` 처럼 작은 모듈이 많은 라이브러리의 번들이 작아집니다. strict 가 아닌 CommonJS 파일이 섞인 `iife`·`umd`·`amd`·`cjs` 출력은 그대로 감쌉니다.
