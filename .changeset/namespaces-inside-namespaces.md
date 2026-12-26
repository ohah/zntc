---
"@zntc/core": patch
---

Keep only what is read of a namespace inside of another one, such as `z.iso.date()` and `z.coerce.number()` of zod: 49 KB instead of 255 minified. A file that is needed as a whole keeps only the members that it reads of the namespaces it imports: `import { DateTime } from 'effect'` with the whole namespace as a value has 57 KB instead of 178.
