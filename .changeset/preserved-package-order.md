---
"@zntc/core": patch
---

Load packages and files in the order of their imports with `--preserve-modules`. ES module output loaded all external packages first and CommonJS output all of them last, so `import './polyfill.js'; import 'package'` ran in the wrong order in one of them.
