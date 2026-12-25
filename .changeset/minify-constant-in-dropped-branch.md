---
"@zntc/core": patch
---

`--minify` 가 조건을 접어 없앤 쪽에서도 쓰이던 상수의 선언을 지워, 남은 코드가 없는 이름을 읽던 문제를
고쳤습니다. MobX 와 Redux Toolkit 의 오류 처리 코드에서 나타났습니다.
