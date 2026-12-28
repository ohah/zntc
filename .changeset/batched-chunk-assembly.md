---
'@zntc/core': patch
---

Split builds now reserve space for batches of JavaScript and source maps before joining them. Workers measure minified module positions while printing. The emitter skips redundant import checks for modules whose output is already determined by tree shaking.
