---
"@zntc/core": patch
---

`--preserve-modules --format=cjs` 출력에서 쓰이지 않아 빠진 파일의 이름을 읽으면 ReferenceError 가 나던 문제를
고쳤습니다. 이제 그 이름은 `undefined` 입니다.
