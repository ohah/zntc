---
"@zntc/core": patch
---

Keep all names of a namespace that an entry exports. With `--minify`, `import * as ns from "./a.js"; export { ns }` exported an empty object, or only the names that the bundle itself reads.
