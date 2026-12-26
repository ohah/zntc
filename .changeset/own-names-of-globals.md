---
'@zntc/core': patch
'@zntc/wasm': patch
---

Keep a single file for older targets working when it has a variable of its own with the name of a global. `const Array = 2; [...list, ...more]` for ES5 stopped with "Array.isArray is not a function", because the helper at the top of the file read that variable. It is written as `Array$1` now, and an export keeps its name.
