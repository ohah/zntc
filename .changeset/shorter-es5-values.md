---
"@zntc/core": patch
"@zntc/wasm": patch
---

Write shorter ES5. Template strings use `"".concat(value)` instead of a helper for every value, the properties behind a spread are copied with one call instead of one for each, and `const [a, b] = useState()` reads both values at once where nobody can see a difference. The texts of the helpers are half as long. In 151 packages the helpers shrink from 783 KB to 485 KB, and code for ES5 by 2.6 percent. Results and the order of calls stay as in the source; the getter of a half accessor behind a spread is no longer lost.
