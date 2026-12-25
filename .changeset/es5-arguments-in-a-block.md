---
"@zntc/core": patch
---

With an ES5 target, a function with parameter defaults may use `arguments` inside of a block, a loop or a `switch` again. The build failed with "Post-transform semantic graph refresh failed", for example for three and vue.
