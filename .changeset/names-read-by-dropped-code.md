---
"@zntc/core": patch
---

Leave out what only unused functions read of a namespace. `z.iso.date()` of zod 4.6.7 has 56 KB instead of 65 minified, `z.object()` 81 instead of 85: a function that nobody calls reads `core.regexes[format]`, which kept all regular expressions, and the unused methods of `z.object()` kept their helpers.
