---
"@zntc/core": patch
---

Drop an unused call marked with `/* @__PURE__ */` also when it stands in parentheses, which is how TypeScript writes classes for ES5, and when it is the last of a chain, such as `styled.div.withConfig({})(css)`.
