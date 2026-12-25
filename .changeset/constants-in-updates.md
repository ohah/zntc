---
"@zntc/core": patch
---

Show a changed number or boolean after a save. `import { SIZE } from './config'` was replaced by the value in development on the web, so after an edit of `config.js` the page ran again with the old value until it was loaded anew.
