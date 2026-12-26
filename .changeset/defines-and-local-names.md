---
"@zntc/core": patch
---

A `define` stands for a global name only: `let __DEV__ = 3`, or `process.env.NODE_ENV` below an own `process` variable or import, are no longer replaced. `{ __DEV__ }` gets the value of the define, and a label of that name stays.
