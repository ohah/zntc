---
"@zntc/core": patch
---

Run the CommonJS module of `export * from './x.cjs'` when the module around it is first used. It ran while the bundle was still being set up, so `import('vue')` lowered to ES5 failed with "__tdz is not a function".
