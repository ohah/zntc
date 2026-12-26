---
"@zntc/core": patch
"@zntc/wasm": patch
---

Keep the arguments of an unused call that is marked with `/* @__PURE__ */` valid. `make(...list)` left `...list` as a statement, which is a syntax error. With `minifySyntax` alone the comment stayed in front of an argument (`/* @__PURE__ */ effect()`), so the next bundler dropped that call. The mark is written once now, not twice, and only in front of its own call.
