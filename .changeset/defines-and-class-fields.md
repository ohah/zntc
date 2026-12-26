---
"@zntc/core": patch
"@zntc/wasm": patch
---

Leave the name of a class field alone when a `define` has the same name. `class A { static __DEV__ = 1 }` with `--define:__DEV__=false` became `static false = 1`.
