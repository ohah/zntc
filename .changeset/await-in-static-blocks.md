---
'@zntc/core': patch
'@zntc/wasm': patch
---

Accept `await` in an async arrow function inside of a static block: `static { (async () => { await ready; })(); }`. It was refused for every target. The block itself still may not use it.
