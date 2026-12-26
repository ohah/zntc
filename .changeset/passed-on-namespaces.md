---
"@zntc/core": patch
---

Leave the object of a namespace out when a program only reads members of it that are known: `import { z } from 'zod'` and `import z from 'zod'` give the same output as `import * as z from 'zod'`. With the default import all of zod was in the bundle, 281 KB instead of 58 minified.
