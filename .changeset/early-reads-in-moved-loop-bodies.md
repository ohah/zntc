---
"@zntc/core": patch
---

ES5 output: reading a `let`, `const` or class too early throws a `ReferenceError` again in a loop body that contains `yield` or `await` together with a `var`, `break`, `continue` or `return`. It gave `undefined`, or the value of the previous round.
