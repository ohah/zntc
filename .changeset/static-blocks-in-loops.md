---
'@zntc/core': patch
'@zntc/wasm': patch
---

A class with a `var` in its static block, inside a loop whose variable is used by a function, no longer stops the build for ES5 and React Native. The whole process ended there, a dev server included.
