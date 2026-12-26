---
"@zntc/core": patch
---

Fix "w is not a function" when a parameter or a local variable has the name of the variable behind a member of a namespace: `const read = (w) => space.named()` with `const w = ...; export { w as named }` in the other file.
