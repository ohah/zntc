---
"@zntc/core": patch
---

Fix "w is not a function" without `minify` when a parameter has the name of the variable behind a member of a namespace that another file exports: `import { z } from './named.js'; const read = (w) => z.named()`.
