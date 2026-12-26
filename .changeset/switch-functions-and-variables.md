---
'@zntc/core': patch
'@zntc/wasm': patch
---

Let a function in a `case` use a `let`, `const` or class of the same `switch` in CommonJS, IIFE and UMD output of a module. It failed with "ReferenceError: x is not defined".
