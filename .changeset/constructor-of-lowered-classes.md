---
"@zntc/core": patch
---

Do not list `constructor` in a `for…in` loop over an instance of a class with `extends` in ES5 and React Native output. A class with `extends null` works there, too.
