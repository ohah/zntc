---
"@zntc/core": patch
"@zntc/wasm": patch
---

Compile private methods that call themselves and use the name of their class (`class Tree { #walk() { this.#walk(); new Tree(); } }`). Targets below ES2022 and React Native refused the file with `TransformError` or ZNTC0300.
