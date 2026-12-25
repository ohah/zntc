---
"@zntc/core": patch
---

A class that reads its own name in a computed key, as in `class C { [C.x]() {} }`, compiles for older targets and throws the `ReferenceError` of the source. With `--target=es5` the compiler crashed or gave the method a wrong name, and a field like `static [C.x] = 1` failed for every target below `es2022`.
