---
"@zntc/core": patch
---

Read the right variable in a field initializer when the constructor has a variable of the same name in a block or a loop: `class C { z = x; constructor() { { let x = 1; } } }` gave `undefined` in ES5 and React Native. For React Native a variable, parameter or function of that name in the constructor itself stopped the build.
