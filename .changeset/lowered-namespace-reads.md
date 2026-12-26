---
"@zntc/core": patch
---

Declare a namespace that lowered code reads as a value. `import * as lib from './lib.js'; lib.f(await x)` in a bundle for ES5, and `lib?.f()` for ES2019 and below, stopped with "lib is not defined". `lib?.f` is written as `lib.f` now, since a namespace is always there.
