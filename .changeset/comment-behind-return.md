---
"@zntc/core": patch
"@zntc/wasm": patch
---

Keep the value of an arrow function that starts with a comment of several lines when it becomes a normal function (`--target=es5`). `return` was followed by a line break, so the function returned undefined.
