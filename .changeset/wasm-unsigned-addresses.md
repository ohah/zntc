---
"@zntc/wasm": patch
---

Keep reading bundle output and diagnostics after large inputs grow WebAssembly memory past 2 GiB. JavaScript could interpret a valid address as a negative offset and throw a RangeError.
