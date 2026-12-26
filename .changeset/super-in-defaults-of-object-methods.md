---
'@zntc/core': patch
'@zntc/wasm': patch
---

Read `super` in a default value of an object method from the object, also inside of an async method or a static block of a class for ES2015 to ES2021. It read the parent of the class.
