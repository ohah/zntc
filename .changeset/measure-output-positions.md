---
'@zntc/core': patch
---

Compute source map positions faster for minified module bodies by skipping a second newline search for single-line output and counting UTF-16 units in blocks on supported CPUs.
