---
"@zntc/core": patch
---

A file that imports itself, as in `import * as self from './self'`, runs in development, in React Native bundles and behind `require()`. It stopped with "__toCommonJS(...) is not a function" or with a name that is not defined.
