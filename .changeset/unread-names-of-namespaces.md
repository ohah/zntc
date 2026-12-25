---
"@zntc/core": patch
---

Bring only the members that a program reads into the bundle when a package exports a namespace next to its functions (`import * as z from "./external.js"; export { z, z as default }`, `export * as locales from "./locales.js"`), also when the namespace is reached through several files or is a member of another namespace. `import { map } from "zod"` had grown from 115 KB in 0.1.10 to 327 KB.
