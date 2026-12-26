---
"@zntc/core": patch
---

Keep what the body of a loop writes to its variable when a function in the body uses the variable, as in `for (let i = 0; i < 3;) { list.push(() => i); i++; }`. For ES5 and React Native the change was lost, and this loop never ended.
