---
"@zntc/core": patch
---

Keep the calls in an expression whose value nobody uses. `const root = createRoot().element` disappeared with its call when `root` was unused, and so did a call in the arguments of one marked with `/* @__PURE__ */`, in a computed key and in a static field of a class. Unused values with a type (`{ … } as const`, `satisfies`) and template strings are dropped now.
