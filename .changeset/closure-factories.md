---
"@zntc/core": patch
---

Remove unused ESM initializers that only construct closures, including calls to imported factory functions. Keep effects in arguments and parameter defaults.
