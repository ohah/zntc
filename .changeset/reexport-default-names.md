---
"@zntc/core": patch
---

`export { default as x } from "./x"` gives the right value for CommonJS modules and assets.

- An ES module entry that re-exported several of them gave every name the value of the last one, and failed to parse with `--preserve-modules`. The same happened to equally named members of two CommonJS modules.
- An asset such as `./file.txt` behind such a re-export was an undefined variable or the value of another module.
