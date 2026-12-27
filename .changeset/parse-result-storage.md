---
'@zntc/core': patch
---

Keep the parsed arrays in a separate block owned by the module so small linker edits no longer grow storage in proportion to the whole syntax tree.
