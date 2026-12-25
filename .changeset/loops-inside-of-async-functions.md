---
"@zntc/core": patch
---

For ES5 and React Native, a `for (let …)` loop with a function in its body no longer stops the compiler if it is in a function inside of an `async` or generator function.
