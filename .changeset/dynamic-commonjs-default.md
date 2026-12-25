---
"@zntc/core": patch
---

With `--splitting`, the default of `import()` of a CommonJS file follows the same rule as a static import. For a file that sets `__esModule`, an ES module (`.mjs` or `"type": "module"`) got `exports.default`, often `undefined`, instead of `module.exports`.
