---
"@zntc/core": patch
"@zntc/wasm": patch
---

Keep the names of methods and fields when bundles are minified. A method, getter or field called `module` or `exports` in a CommonJS file got the short name of the wrapper's parameter, so nobody could call it. One called `undefined` became `void 0() {}`, and the bundle was a syntax error.
