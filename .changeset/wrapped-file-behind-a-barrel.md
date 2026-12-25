---
"@zntc/core": patch
---

Run a file that `require()` reads, too, when it is imported through another file (`export * from "./time.js"`). Its exports were `undefined` for the importer: `up is not a function`.
