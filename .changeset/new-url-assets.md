---
"@zntc/core": minor
---

- `new URL("./logo.svg", import.meta.url)` emits the file and points to it. The URL was left as it was and led nowhere. It follows `--asset-names` and `--public-path`, and works in split chunks, classic scripts and workers. A file that does not exist is a warning.
- `import()` with attributes, such as `import("./data.json", { with: { type: "json" } })`, works in a bundle. It kept the path of the source file and failed when it ran.
- `import defer` is a warning. The module runs right away, which nothing told before.
