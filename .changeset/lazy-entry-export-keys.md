---
'@zntc/core': patch
---

Keep same-named variables in separate modules distinct when loading a route with `zntc dev --lazy`. This fixes a crash in applications using `z.string().max()` from Zod.
