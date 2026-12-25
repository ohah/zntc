---
"@zntc/core": patch
---

Run a CommonJS file at the place of its `import` in the output of `--preserve-modules`. In `import "./e.js"; import f from "./f.cjs"; import "./a.js"` it ran after `a.js`. This holds for files that only ES modules import; a file that is also read with `require()` runs when the first reader asks for it, as before.
