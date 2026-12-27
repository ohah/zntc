---
'@zntc/core': patch
---

Fix ES5 spread calls such as `fn(...args)` when the function has no `apply` method or defines its own, as in arktype. Method calls keep their receiver through parentheses and getters that reassign the variable.
