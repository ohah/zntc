---
"@zntc/core": patch
---

Keep the names of the functions in an object literal with a computed key at the top of a module when minifying for ES5, as in `{ [key]: 1, load() {} }`. A name such as `load` was shortened, and two function expressions with one name got different names in readable output.
