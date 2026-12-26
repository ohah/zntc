---
"@zntc/core": patch
---

Give each file its own default of a CommonJS package. A package that was compiled from ES modules (it sets `__esModule`) has two answers for `import x from "pkg"`: `.mjs` files and packages with `"type": "module"` get `module.exports`, as in Node.js, other files get `exports.default`. With `splitting`, `import()`, and defaults or namespaces that one file passes on to another, all files got the answer of the one that was read first. So `x` could be the object around the default ("x is not a function", or an undefined component in React) as soon as a second package imported the same file in the other way. Which file was read first also depended on the number of threads, so a build with `--jobs=4` could differ from one with `--jobs=16`.
