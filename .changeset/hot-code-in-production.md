---
"@zntc/core": minor
---

Bundles that are not built for development no longer contain `if (import.meta.hot) { … }`, nor modules that only this code imports. `import.meta.hot` is `undefined` there, unless `define` gives it another value. Single files compiled with `transpile()` keep it.
