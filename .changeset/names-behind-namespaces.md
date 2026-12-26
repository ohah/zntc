---
"@zntc/core": patch
---

Fix wrong values in minified bundles: a short name inside a function could be the one of a variable that the function reads as `core.name` or through an exported namespace. It happened when the namespace is also used as a value and has its names from `export *`, or with `export * as inner`; zod stopped with "init is not a function".
