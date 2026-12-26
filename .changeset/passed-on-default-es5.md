---
"@zntc/core": patch
---

Pass on a default export with `--preserve-modules --format=cjs` and `--target=es5` again: `export { default as x } from "./a.js"` was `undefined`, and with `--minify` the file stopped with a ReferenceError.
