---
"@zntc/core": minor
---

Unused calls of a function that another module marks with `@__NO_SIDE_EFFECTS__` are removed from the bundle, as long as their arguments have no side effects. They only got a comment before. The mark now also works for arrow functions, in front of `const`, and for default exports.
