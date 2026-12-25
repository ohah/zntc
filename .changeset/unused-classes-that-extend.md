---
"@zntc/core": patch
---

Drop an unused class that extends a class from another file, a variable or a global such as `EventTarget`. It stayed in the bundle with all that it needs: one name from `three` was 190 kB instead of 60. Errors of code that nobody uses are not preserved, for example when the extended name does not exist.
