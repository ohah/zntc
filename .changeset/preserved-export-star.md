---
"@zntc/core": patch
---

Give the names of `export * from "./a.js"` their values in `--preserve-modules --format=cjs` output. All of them were `undefined`, also in the entry of a library.
