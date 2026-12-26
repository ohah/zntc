---
"@zntc/core": patch
---

Build classes with a base class or a computed key like `[Symbol.iterator]` for ES5 and React Native when they stand in a loop with `await` or `yield` whose variable is used by a function. The build was refused.
