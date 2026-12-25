---
"@zntc/core": patch
---

Lower a single file to ES5 that has an `export default` without a name and an async or generator function with functions inside. The compiler stopped with "generator storage lost an exact statement owner".
