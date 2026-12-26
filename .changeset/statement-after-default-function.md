---
"@zntc/core": patch
---

Accept a statement in parentheses after `export default function () {}`, as in `export default function () {}` followed by `(function () { … })()`. It was reported as "Anonymous function declaration cannot be invoked". Empty parentheses that are not the parameters of an arrow function are an error now, as in `();`.
