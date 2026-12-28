---
'@zntc/core': patch
---

Skip namespace expansion during linking when a module has no nested bindings that could hide imported names. Reuse chunk lookups when checking the remaining references.
