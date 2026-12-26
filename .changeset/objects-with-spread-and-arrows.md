---
"@zntc/core": patch
---

Accept `({ ...options, onChange: (value = 1) => value })`: an object in parentheses that begins with a spread and has an arrow function with a default value. It was refused as a syntax error.
