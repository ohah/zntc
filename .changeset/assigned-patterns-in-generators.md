---
"@zntc/core": patch
---

Lower an array pattern that is assigned inside a block of a generator or async function for ES5, as in `while (b) { let a; [a, b] = [1, 2]; yield a; }`. The process ended with "iterator expression cannot move its source reference", so apps with a current `@apollo/client` could not be built.
