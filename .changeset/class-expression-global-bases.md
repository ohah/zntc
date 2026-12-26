---
"@zntc/core": patch
---

Build class expressions whose base is an expression with a global name, like `f(class extends (Map) {})` or `class extends (0, Error) {}`, for ES5 and React Native again. The build was refused when nothing in front of the class in the file had to be lowered.
