---
"@zntc/core": patch
---

`export { name } from "./file"` and `import x from "./barrel"` are errors when the name does not exist. A name that a file only passes on was not checked, so the bundle used a variable that nobody declares. `export *` never passes the default on, as in Node; `import x from "@apollo/client"` took a default that is not there. In TypeScript, types that a file passes on without `type` are left out, also types of JavaScript packages.
