---
'@zntc/core': patch
---

Leave more out of bundles for older targets. A template string, an object with computed keys, a class or a function whose name is kept no longer stays in the bundle when nobody uses it, just because its form for ES5 calls something. The runtime helpers that only such code called go with it: `import { nanoid } from '@reduxjs/toolkit'` has 0.8 KB instead of 14 KB for ES5, and 0.4 KB instead of 2.7 KB for ES2015.
