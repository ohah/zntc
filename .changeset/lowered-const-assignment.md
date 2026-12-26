---
"@zntc/core": patch
---

`const` 를 `var` 로 낮춘 번들에서도 `const` 에 대입하면 항상 `TypeError` 가 납니다. 전에는 minify 하지 않은 번들에서 값이 바뀌었고, `for (const x of list) x = 1` 은 minify 해도 바뀌었습니다. React Native 번들에서는 `[x] = [1]` 처럼 구조 분해로 대입할 때도 그랬습니다.
