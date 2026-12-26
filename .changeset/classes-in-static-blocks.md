---
"@zntc/core": patch
---

Build a class with private members that has another, unnamed class with private members inside a `static { … }` block, as in `class C { static { new (class { #q = 0 })(); } #p = 0; }`, for ES2015 to ES2021. The build ended with "Generic prepass output failed exact semantic identity validation".
