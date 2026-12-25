---
"@zntc/core": patch
---

`require()` 나 `import()` 로 불러온 ES 모듈에서 객체 메서드의 `var` 가 모듈의 변수로 바뀌던 문제를 고쳤습니다. 메서드끼리 값을 덮어쓰거나 `Identifier has already been declared` 로 실행되지 않았습니다(`d3`).
