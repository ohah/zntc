---
"@zntc/core": patch
---

- `import.meta.hot` works in modules that import something. There it was an empty object in development, so `accept`, `dispose` and `data` had no effect.
- `import.meta.hot.accept("./dep", callback)` and the form with a list work. The dependency runs again and the callback receives its new exports. A module that accepts its dependencies no longer accepts itself with that call.
