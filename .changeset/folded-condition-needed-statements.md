---
"@zntc/core": patch
---

`process.env.NODE_ENV` 같은 조건을 접을 때 남는 쪽이 함수 호출이면, 그 파일의 안 쓰이는 문장이 모두 출력되고
그 문장만 쓰는 import 는 빠지던 문제를 고쳤습니다. Redux Toolkit 이 "weakMapMemoize is not defined" 로
멈추지 않고, 번들도 작아집니다(`configureStore` 하나: 30KB → 8KB).
`--preserve-modules` 는 이제 `--minify` 없이도 안 쓰이는 문장을 출력하지 않습니다.
