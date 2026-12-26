---
"@zntc/core": patch
---

Leave the name of a `define` alone where it is written or deleted, as in `globalThis.__DEV__ = true` or `delete globalThis.__DEV__`, and where it is a property of another object. The output was `false = true`, a syntax error.
