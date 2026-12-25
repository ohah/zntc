---
"@zntc/core": patch
---

Read a path such as `"./compile.js"` in `sideEffects` of a `package.json` as that one file. Every file of the package with the same name was kept, for example `v4/core/compile.js` of zod. A name without a folder (`"*.css"`) still matches in all folders.
