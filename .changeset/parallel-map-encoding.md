---
'@zntc/core': patch
---

Build declaration tables only when printing TypeScript namespaces. Large split builds now encode independent source maps in parallel, reuse name indices within each module, and avoid repeated scans of chunk exports.
