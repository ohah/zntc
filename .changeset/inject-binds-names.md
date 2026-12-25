---
"@zntc/core": minor
---

`inject` / `--inject:<file>` now binds names: a module that uses a name without declaring it imports it from the injected file that exports it, also for the `React.createElement` of classic JSX. The files run before everything the entry imports, and exports nobody uses are dropped.
