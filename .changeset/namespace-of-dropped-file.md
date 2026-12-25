---
"@zntc/core": patch
---

Keep an exported namespace in preserved ES modules when the file that names it is not part of the output. An entry with `export { ns } from "./names.js"` exported nothing if `names.js` only passes names on.
