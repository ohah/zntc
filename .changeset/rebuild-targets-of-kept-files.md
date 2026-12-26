---
"@zntc/core": patch
---

A rebuild in `watch()` or the dev server no longer reads beyond the end of a list, which could crash it, when a file dropped out of the app.
