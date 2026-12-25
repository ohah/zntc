---
"@zntc/core": patch
---

Give a namespace that is a member of another namespace its value. `import * as outer from "./b.js"`, where `b.js` exports `import * as ns from "./a.js"`, had a member that read an undeclared variable. Members from `export * as ns` were copies, so `outer.ns === ns` was false.
