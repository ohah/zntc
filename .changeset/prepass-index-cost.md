---
'@zntc/core': patch
---

Reduce memory and repeated syntax tree scans during production builds. The bundler now defers namespace indexing for ordinary named imports and keeps smaller records when validating transformed identifiers.
