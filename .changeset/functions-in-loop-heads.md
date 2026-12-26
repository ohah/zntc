---
'@zntc/core': patch
'@zntc/wasm': patch
---

Give a function in the head of a `for (let …)` loop the variables of its own iteration in ES5 and React Native output, as one in the body has them. `for (let i = 0; i < 2; list.push(() => i), i++)` gave every function the last value. The same goes for functions in the pattern of `for (const [a, get = () => a] of list)`, for ES5 output of `for (const [a] in object)` with a function in the body, and for loops inside of loops.
