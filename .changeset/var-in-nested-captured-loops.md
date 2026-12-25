---
"@zntc/core": patch
---

Keep the value of a `var` that is declared in a loop inside of another loop, when functions in both loops use their variables. Lowering to ES5 stopped with "invalid transform semantic edit: InvalidSymbol", and React Native got `undefined` after the loops. Patterns such as `var { a } = b` lost their value in a single loop as well.
