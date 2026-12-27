---
'@zntc/core': patch
---

Reduce peak memory when bundling with source maps. Reuse source text while the bundle is being written, release module output as it is joined and avoid copying the finished map. Fix cleanup if source map allocation fails.
