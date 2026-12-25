---
"@zntc/core": patch
---

Preserved modules no longer write an empty file for every external package.

`export { name } from "pkg"` of an external package in an IIFE gives the same error as an import does, unless `globals` names its variable. The value was undefined.
