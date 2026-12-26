---
'@zntc/core': patch
---

Code that never runs no longer keeps other code in a bundle. What stands behind `return`, `throw`, `break` or `continue` is dropped, and dead branches such as `if (process.env.NODE_ENV !== "production") { … }` are folded before tree shaking also without `--minify`. `import { computed } from 'vue'` is less than 6 kB instead of 31, minified.

`--minify` also drops unused names from declarations of several, such as `var a, b;`, not only from those of one.

With `--minify` a class in a dead branch made the build fail (`Post-transform semantic graph refresh failed`), and an arrow function with a parameter in a dead branch switched off all folding for its file.
