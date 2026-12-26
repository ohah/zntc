---
"@zntc/core": patch
---

Async generators that use `arguments` can be built for ES2015 to ES2017 when they are methods or have a parameter with a default. They ended with a build error.
