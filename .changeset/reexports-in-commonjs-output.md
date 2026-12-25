---
"@zntc/core": patch
---

With `--format=cjs`, `import "pkg"` and `export * from "pkg"` of an external package load it, and `export { name } from "pkg"` and `export * as all from "pkg"` of an entry can be read. The first two were dropped without a word, the others stopped with a ReferenceError. `export * from "./file.cjs"` of an entry runs the file and passes its names on.
