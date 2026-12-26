---
"@zntc/core": patch
---

Fix "require_x is not defined" with `splitting` when a file imports a name of a CommonJS file in another chunk and does not use it.
