---
"@zntc/core": patch
---

`--minify-whitespace`(`--minify` 포함)로 만든 번들에서 가져온 값을 담는 줄(`var x = require_y().z;`)에
남아 있던 공백과 줄바꿈을 없앴습니다.
