---
'@zntc/core': patch
'@zntc/wasm': patch
---

Build `catch (e) { var e = 1; }` for ES5 and React Native also inside of a loop whose variables are kept by a function, and give the caught value the new value inside of async functions and generators. The build was refused, or the old value stayed.
