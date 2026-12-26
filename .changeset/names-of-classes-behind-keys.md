---
"@zntc/core": patch
---

Give classes with computed field keys the name of the variable or property they are assigned to for es2015 to es2021: `view = class { [key] = 1 }` had an empty `name`.
