---
"@zntc/core": patch
---

Read the default of a CommonJS module through the namespace of an ES module: `import * as ns from './barrel.js'` with `export { default as X } from './x.cjs'` in the barrel. The bundle stopped with "__toESM is not defined", and `new ns.X()` called `X` instead.
