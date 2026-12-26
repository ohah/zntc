---
"@zntc/core": patch
"@zntc/wasm": patch
---

Give CommonJS files the `require` that they ask for. `typeof require` in such a file is now `"function"` in every output format, as in webpack and Rspack. A browser has no `require`, so UMD files took the wrong path there: `import 'moment/locale/ko'` stopped with "Cannot read properties of undefined". `typeof module`, `typeof exports` and `typeof define` are known, too, so minified output no longer contains the unused half of a UMD header, and a page with an AMD loader no longer takes the packages out of the bundle. A `require` that is used as a value, or called with a computed path, throws `MODULE_NOT_FOUND` where there is none, and works in ES modules for Node.
