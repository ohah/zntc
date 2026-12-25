---
"@zntc/core": patch
---

Start apps with lazy routes when JSX is `automatic`. With `--splitting` the JSX runtime went into a shared chunk that did not pass it on, and the page stopped with `ReferenceError: require_react_jsx_runtime is not defined`.
