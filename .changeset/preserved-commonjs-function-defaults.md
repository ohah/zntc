---
"@zntc/core": patch
---

`--preserve-modules --format=cjs` 에서 `require()` 로 부르는 ES 모듈이 기본값·나머지·구조 분해 매개변수를 가진
함수를 export 하면 "InvalidCrossChunkExport" 로 빌드가 멈추던 문제를 고쳤습니다. `d3`, `@apollo/client` 등이 해당합니다.
