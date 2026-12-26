---
"@zntc/core": patch
"@zntc/wasm": patch
---

Keep the name of a class for its static fields when one file is minified with `keepNames` (`transpile()`, `zntc file.js`). `static id = this.name` saw the short name, because the real one came back only behind the class. Bundles were right.
