---
"@zntc/core": patch
---

Run the statements of a file that only call or assign when a name comes through it, also with `"sideEffects": false`. zod sets the texts of its errors in such a statement: without it `z.string().min(3)` said "Invalid input" instead of "Too small: expected string to have >=3 characters".
