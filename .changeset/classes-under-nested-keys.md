---
"@zntc/core": patch
---

Build unnamed classes that are the values of computed static fields inside each other, as in `class A { static [k] = class { static [k] = class {} } }`, for ES2015 to ES2021. The build ended with "runtime computed-key name reference has no producer SymbolId".
