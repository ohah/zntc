---
"@zntc/core": patch
---

ES5 and React Native: build a class with methods that uses the variable of a loop with `yield` or `await`, as in `for (const item of list) { class Row { static key = item; draw() {} } await show(Row); }`. The build stopped with "Generic prepass output failed exact semantic identity validation".
