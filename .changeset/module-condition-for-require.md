---
'@zntc/core': minor
---

For the platforms `browser` and `neutral`, `require('x')` now takes the `module` condition of `exports`, as `import` does. A package that is imported in one file and required in another is in the bundle once, not as an ES module and again as CommonJS. `require('vue')` alone is 240 kB instead of 645, minified.

What changes: for a package with a `module` condition, `require('x')` gives the namespace of the ES module, so a default export is at `require('x').default`. `platform: 'node'` and `'react-native'` stay as they are.
