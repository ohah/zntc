---
"@zntc/core": patch
---

Lower a class with a computed key in front of a private name for ES5 when the variables for both would get the same name, as in `class { [key]() {} #b() {} }`. The process ended with "DuplicateBinding", for example for `lru-cache` 11.
