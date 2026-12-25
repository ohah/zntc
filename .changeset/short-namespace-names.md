---
"@zntc/core": patch
---

Keep the folder of the build out of the output. The internal variables for namespaces were named after the absolute paths of the files, and `--target=es5` with `--splitting` or `--preserve-modules` wrote these paths as text. The same source gave a different output in each folder. The names are a short hash of project-relative paths now.
