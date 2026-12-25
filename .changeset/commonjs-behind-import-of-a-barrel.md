---
"@zntc/core": patch
---

Keep CommonJS modules that a file behind `import()` re-exports, and all of their names when the default is used. `import('./barrel.js')` gave `undefined` for `export { default as X } from './x.cjs'`.
