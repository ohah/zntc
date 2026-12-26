---
"@zntc/core": patch
---

Leave the unused exports of a module out when `ns.f(...args)` is lowered for ES5, or `ns.f?.()` for ES2019 and below. `import { z } from 'zod'` had the texts of all languages and was four times as large for ES5 as for ES2015.
