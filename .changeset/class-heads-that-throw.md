---
"@zntc/core": patch
---

Keep an unused class in a function, a block or a `try` for ES5 when creating it can throw or run code, for example `class C extends Base {}` where `Base` is no class. It was left out with `--minify-syntax`, and the error with it.
