---
"@zntc/core": patch
---

Prune unused CommonJS exports when a folded block runs a check before forwarding a module. Preserve execution order and keep all exports when another statement can observe them.
