---
"@zntc/core": patch
---

Pass on the names of an ES module that a CommonJS file requires when both are in different output files. With `--splitting --format=cjs` the file with `export * from "./a.js"` read variables that it does not have, and with `--preserve-modules --format=cjs` it kept the first value of a `let`.
