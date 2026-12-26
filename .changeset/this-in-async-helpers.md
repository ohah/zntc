---
'@zntc/core': patch
'@zntc/wasm': patch
---

Leave `this` undefined in an async method that is called without its object, in output for targets without async functions. It was the global object when the file is not strict code, such as a CommonJS file with a class: `const { load } = new Store(); load()`.
