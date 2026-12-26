---
'@zntc/core': patch
'@zntc/wasm': patch
---

Keep the `?.` of `super.method?.()` in React Native output. It called the method in any case and threw a TypeError when the parent class does not have it.
