---
"@zntc/core": patch
---

`import * as ns from "./x"; export { ns }` works in a file that is loaded with `require()`, also with `--splitting` and `--preserve-modules`. The namespace was `undefined`, or the output declared a variable twice and could not be parsed.
