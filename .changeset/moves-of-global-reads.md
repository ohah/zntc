---
"@zntc/core": patch
---

Fix a crash with `minify`, for example with `@angular/core`: a file with `(() => location)()` and an imported constant read memory that was already freed.
