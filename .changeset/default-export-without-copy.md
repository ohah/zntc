---
"@zntc/core": patch
---

`export default x` 에서 `x` 에 다시 값을 넣는 코드가 없으면 번들이 따로 변수를 만들지 않고 `x` 를 그대로
씁니다. `lodash-es` 전체를 minify 한 번들이 약 6% 작아집니다.
