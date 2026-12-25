---
"@zntc/core": patch
---

Treat a bundled file as an ES module when top-level `await` is its only module syntax. In CJS, IIFE, UMD and AMD output the `await` was left outside of any function, which is a syntax error.
