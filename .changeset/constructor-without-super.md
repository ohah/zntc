---
"@zntc/core": patch
---

Lower a class with fields whose constructor never calls `super()`, such as one that returns another object. The build stopped with "Generic prepass output failed exact semantic identity validation".
