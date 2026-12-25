---
"@zntc/core": patch
---

Lower `let`, `const` and patterns in the `case` of a `switch` that stands in a loop of an async or generator function. The compiler stopped with "invalid transform semantic edit: InvalidSymbol".
