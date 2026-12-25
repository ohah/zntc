---
"@zntc/core": patch
---

Give every file its own variables after a save that only changes the order of files. Variables with the same name in different files are numbered in that order, and `watch()` kept old code for a file whose number had gone to another one, so `const same` of one file had the value of another.
