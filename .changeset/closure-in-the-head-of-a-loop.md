---
"@zntc/core": patch
---

Lower a function in the head of a loop that reads the variable of the loop, as in `for (const x of (read = () => x, list))`, when another variable in the file has the same name. The compiler stopped with "invalid transform semantic edit: InvalidScope".
