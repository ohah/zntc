---
"@zntc/core": patch
---

Read the real global when lowered private fields need `WeakMap` or the value of a `define` names one (`Math.max(a, b)`), also if another file of the bundle has a top-level variable with that name.
