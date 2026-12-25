---
"@zntc/core": patch
---

A bundle with an ES5 target no longer fails with "Identifier '__values' has already been declared" if a package brings a function with the name of a runtime helper, as tslib does. This is why `require('@apollo/client')` did not work.
