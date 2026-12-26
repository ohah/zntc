---
"@zntc/core": patch
---

Make classes in ES5 and React Native output smaller: a constructor no longer checks `this` where `super()` has certainly returned, and the fields of a class are defined with one call.
