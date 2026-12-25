---
"@zntc/core": patch
---

Run a module before a member of its namespace is read in React Native release bundles. `ns.x` was `undefined` when `ns` came from `export * as ns from "./a.js"` in another file.
