---
"@zntc/core": patch
---

Write no object for a namespace without `minify` when a parameter has the name of one of its members: `(issue) => util.issue(issue)` calls the function directly, and unused members of `util` are left out.
