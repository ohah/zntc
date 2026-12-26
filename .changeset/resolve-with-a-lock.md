---
"@zntc/core": patch
---

Fix a rare crash while an app is bundled that imports names from a package with a large index file, such as `@apollo/client`.
