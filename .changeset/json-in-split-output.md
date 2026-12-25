---
"@zntc/core": patch
---

Keep JSON modules in the output of `--splitting`, `--preserve-modules` and `zntc build`, where every import of one ended in `ReferenceError: _default is not defined`. With `--preserve-modules` a JSON module becomes `data.json.js`, `import("./data.json", { with: { type: "json" } })` works in every bundled output, and a file keeps all exports it declares, also with `--minify`.
