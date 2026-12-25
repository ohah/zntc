---
"@zntc/core": patch
---

Give `import()` the default export in the output of `--preserve-modules --format=cjs`. `m.default` was an object with all exports, and the values were copies from the moment of loading. The output calls `require()` now: `Promise.resolve().then(() => require("./lazy.js"))`.
