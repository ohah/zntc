---
"@zntc/core": patch
---

Build `const X = class extends HTMLElement { … }`, and every other class without a name that is kept in a `const` and extends a global, for ES5 and React Native. The build stopped with an error.
