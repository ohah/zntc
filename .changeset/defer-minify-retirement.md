---
'@zntc/core': patch
---

Inspect function scopes for removal only when syntax minification actually changes a module. Unchanged modules avoid a full scan of the original function bodies and a copy of the scope history.
