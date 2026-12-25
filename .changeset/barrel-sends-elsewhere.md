---
"@zntc/core": patch
---

Show the new component when a barrel points to another file. After a save of `index.ts` from `export { A as Button } from './a'` to `export { B as Button } from './b'`, the files that import `Button` from it kept the old one, on the page and in the bundle of `watch()`. They are part of the update now.
