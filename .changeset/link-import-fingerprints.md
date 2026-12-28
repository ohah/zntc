---
'@zntc/core': patch
---

Reduce linking work in large bundles by recording import destinations as bindings resolve and skipping namespace analysis for modules that only export local values.
