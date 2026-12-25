---
"@zntc/core": patch
---

Declare the namespaces that a module exports. `export { ns } from "./b.js"`, where `b.js` has `import * as ns from "./a.js"; export { ns }` or `export * as ns from "./a.js"`, read a variable that did not exist (zod, csso). With `--splitting` the output named a variable without a declaration (`Export 'a_ns' is not defined in module`), and a module that is also opened with `import()` stopped the build with `MissingWrapperSymbol`.
