---
"@zntc/core": patch
---

With `--format=cjs`, names that are imported from an external package show the value that the package has now. `import { count } from "pkg"` was copied into a variable when the file started. The output reads `import_Pkg.count` at every use, and the default as `value.default`.
