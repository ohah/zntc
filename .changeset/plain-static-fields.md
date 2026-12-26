---
'@zntc/core': patch
'@zntc/wasm': patch
---

Write static class fields with a plain value without a function around it. `static size = 1` became `Foo.size = (function() { "use strict"; return 1; })()` for targets below ES2022 and with `useDefineForClassFields: false`; it is `Foo.size = 1` now. An unused object whose computed keys are read from another object also leaves bundles for ES5.
