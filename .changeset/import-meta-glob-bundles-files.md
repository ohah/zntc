---
"@zntc/core": patch
---

Bundle the files that `import.meta.glob()` finds. They used to be left out, so the output failed as soon as it loaded one. Each call follows its own options, lists of patterns, exclusions and `query` work, and a call that cannot be expanded is the error `ZNTC0206`.
