---
'@zntc/core': patch
---

Reduce memory traffic when writing large source maps by reserving space for the mappings first and the original source text after the mappings have been encoded.
