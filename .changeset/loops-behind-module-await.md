---
"@zntc/core": patch
---

Lower loops, blocks, `switch` and `try` that follow a top-level `await`. When a function in them used one of their variables, or a pattern declared one, the compiler stopped, for example with "invalid transform semantic edit: InvalidSymbol" or "TLA body reference scope handoff failed".
