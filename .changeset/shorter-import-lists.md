---
"@zntc/core": patch
---

Import only the names that a chunk reads with `--splitting`. A chunk with `import * as ns` of a module in another chunk listed all exports of that module, although it read one.
