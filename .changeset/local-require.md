---
"@zntc/core": patch
"@zntc/wasm": patch
---

Do not take a call for an import when the file has a `require` of its own. Files made by Browserify contain `function (require, module, exports) { require('./x') }`. The build failed because it could not find `./x`, or the bundle contained another file with that name.
