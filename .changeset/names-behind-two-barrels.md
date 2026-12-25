---
"@zntc/core": patch
---

Pass on names that are only known when the program runs through any number of files. With `export * from "./a"` and `export * from "pkg"` or `export * from "./old.cjs"` in that file, `import * as all` had these names as undefined, in development and for React Native also those of a namespace that is used as a value.
