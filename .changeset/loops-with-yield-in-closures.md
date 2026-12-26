---
'@zntc/core': patch
---

generator 는 있고 `let` 이 없는 엔진(예: Safari 10)으로 빌드할 때, 클로저가 변수를 붙잡는 `while` · `do` · `for-in` · `for-of` 반복문 안에 `yield` 가 있으면 번들이 문법 오류가 되던 문제를 고칩니다.
