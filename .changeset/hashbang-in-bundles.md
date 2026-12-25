---
"@zntc/core": patch
---

Keep the `#!` line of an entry as the first line of its bundle in every format, and drop those of other modules. Source maps are right again when a directive like `"use strict"` is moved to the top of a file.
