---
"@zntc/core": patch
---

Read every exported variable through `import * as ns` in preserved CommonJS files. With `--minify` or a target below ES2015, all but the first of neighbouring `export const` declarations were `undefined`, without an error.
