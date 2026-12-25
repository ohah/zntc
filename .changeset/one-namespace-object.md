---
"@zntc/core": patch
---

Use one object for a namespace with `--splitting` and `--preserve-modules`. `z.iso.date()` with `export * as iso` inside of `export * as z` called another function or threw, a namespace was not equal to itself in two chunks, and its object was repeated in every chunk that uses it.
