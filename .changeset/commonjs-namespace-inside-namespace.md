---
"@zntc/core": patch
---

Read the namespace of a CommonJS file inside of another namespace in preserved files: `import { z } from "./names.js"; z.code.f()`, where `names.js` has `export * as z` and that file `export * as code from "./code.cjs"`, ended with "__toESM is not defined".
