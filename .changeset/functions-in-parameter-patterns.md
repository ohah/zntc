---
"@zntc/core": patch
---

Build functions such as `function field({ onChange = (event = {}) => event }) {}` for ES5: a default in a parameter pattern that is itself a function with a default or a pattern. The build stopped with "Post-transform semantic graph refresh failed".
