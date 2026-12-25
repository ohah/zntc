---
"@zntc/core": patch
---

`--target=es5` 번들이 작아졌습니다. 다른 파일의 `const`·`let`·`class` 를 초기화 전에 읽는지 검사하는 코드는
서로 import 하는(순환) 파일과 그 파일이 부르는 파일에만 남고, 읽는 곳이 없는 헬퍼는 넣지 않습니다.
`lodash-es` 전체를 minify 하면 180KB 에서 99KB 가 됩니다.
