---
'@zntc/core': patch
'@zntc/wasm': patch
---

Build arrow functions with a default value, such as `(b = x) => b`, in loops of async functions and generators for React Native: `for (const x of list) { items.map((b = x) => b); await next(); }` was refused.
