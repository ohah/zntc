---
"@zntc/core": patch
---

Drop `export default name` when nobody reads the default. The statement and everything that `name` needs stayed in the bundle, so a package with a default object of all its functions was included as a whole.
