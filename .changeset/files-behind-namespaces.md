---
"@zntc/core": patch
---

Keep the files behind a namespace. In React Native release bundles `import * as data from "./data.json"` could be an empty object, and with `--splitting` a file that is opened with `import()` could export a namespace that was never declared.
