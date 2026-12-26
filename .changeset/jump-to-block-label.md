---
"@zntc/core": patch
---

Write only the jumps that occur when the body of a loop becomes a function for ES5. `break` to the label of a block, as in `found: { for (const x of list) { keep(() => x); if (x) break found; } }`, gave a syntax error.
