---
'@zntc/core': patch
---

Speed up source map updates after chunk hash replacements and other edits by reusing the current edit interval and measuring unchanged text once.
