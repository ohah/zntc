---
"@zntc/core": patch
---

A `tsconfig.json` above the folder of the entry is found when the entry is a relative path, as in `zntc src/main.tsx`. The search ended at `src`, so settings like `jsx` and `paths` were missing. The same holds for a relative `filename` of `transpile()`.
