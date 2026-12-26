---
"@zntc/core": patch
"@zntc/wasm": patch
---

Give CommonJS files their `__filename` and `__dirname` in ES modules for Node. A bundle with `platform: "node"` and `format: "esm"` that contained, for example, `typescript` stopped with "__filename is not defined in ES module scope". The names are now `import.meta.filename` and `import.meta.dirname`, the path of the output file, as in the `cjs` format.
