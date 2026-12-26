---
"@zntc/core": patch
---

Export the namespace of a CommonJS file with its names. `import { ns } from "./names.js"` with `export * as ns from "./code.cjs"` (or `import * as ns` and `export { ns }`) gave an empty object, or one without `default`, and with `--splitting` and `--preserve-modules` the output read a name that nothing declares.
