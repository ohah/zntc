---
"@zntc/core": patch
---

Replace an entry without imports and exports in place when it calls `import.meta.hot.accept()`. The page was loaded again after the new code had run once.
