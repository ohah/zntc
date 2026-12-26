---
"@zntc/core": patch
"@zntc/wasm": patch
---

Accept template strings that stand behind a tagged one with an escape that has no meaning, such as `String.raw` with `\1` or `\u`. Every later template of the file was refused with "Invalid escape sequence in template literal".
