---
"@zntc/core": patch
"@zntc/wasm": patch
---

Compile `for await (const item of source())` in an async generator for ES2015 to ES2017 when the part behind `of` reads a name that no file declares, such as `Symbol` or `fetch`. The file was refused with ZNTC0300 or `TransformError`.
