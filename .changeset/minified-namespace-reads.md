---
'@zntc/core': patch
---

Reduce work in minified ES module bundles when many files use a few members each from a large namespace. Resolve only those members when all reads are known.
