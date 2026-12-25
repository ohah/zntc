---
"@zntc/core": minor
---

A hot update that a module does not accept goes to the modules that import it, up to those that accept it. Saving a helper that React components use updates these components and keeps their state; the page reloaded before. The modules on the way run again, after their `dispose` callbacks. The page still reloads if the change also reaches the entry without being accepted.

The callback of `import.meta.hot.accept(callback)` is the one of the version that ran before the update, and a module accepts updates only if its newest version says so, as in Vite.
