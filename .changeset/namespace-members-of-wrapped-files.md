---
"@zntc/core": patch
---

Read the members of an exported namespace correctly in split CommonJS and IIFE output when `require()` reads the file of the namespace, too: `import { space } from "./barrel.js"; space.up()` ended with `up is not defined`.
