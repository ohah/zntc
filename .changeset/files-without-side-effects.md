---
"@zntc/core": patch
---

Leave out what a file with `"sideEffects": false` imports when nothing of the file itself is used. `import { mean } from 'd3'` had `d3-transition` and all that it needs in the bundle.
