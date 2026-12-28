---
'@zntc/core': patch
---

Reduce build time by skipping constant and purity analysis when the imported files cannot supply either, and by processing repeated reads of the same ES module import once during tree shaking.
