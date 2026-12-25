---
"@zntc/core": patch
---

Leave a name out of the output that two `export *` give to different values, as the language does. With `--preserve-modules` such a file did not run at all. Files that `export *` from each other no longer end in `Maximum call stack size exceeded` in preserved CommonJS output.
