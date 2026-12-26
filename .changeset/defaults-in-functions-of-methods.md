---
'@zntc/core': patch
'@zntc/wasm': patch
---

Build `{ method() { return (a = b?.c) => a; } }` for ES5 again. An arrow function or a class inside of an object method could not have a default value with `?.`, `??` or a pattern: the build ended with "invalid transform semantic edit".
