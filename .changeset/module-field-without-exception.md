---
'@zntc/core': patch
---

The `module` field of a package always comes before `main`. When `main` was a small file that only chooses between a development and a production file, ZNTC took it instead, which brought in all of the package: `import { getIn } from 'formik'` is 30 kB now, minified, not 62.
