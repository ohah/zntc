---
"@zntc/core": patch
---

With an ES5 target, `for (const x of list) switch (x) { … }` with a function in the `switch` no longer stops the compiler, as it did for marked.
