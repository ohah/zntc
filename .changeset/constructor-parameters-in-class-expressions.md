---
"@zntc/core": patch
---

Write valid code for React Native when a class expression has a constructor with default, rest or destructured parameters, as in `const Store = class { constructor(size = 1) {} }`. The bundle ended in a syntax error.
