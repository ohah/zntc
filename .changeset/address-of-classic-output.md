---
"@zntc/core": patch
"@zntc/wasm": patch
---

Give `import.meta.url` a value in CommonJS, UMD, AMD and IIFE output for the browser and for `platform: "neutral"`. It was an empty string, so `new URL(name, import.meta.url)` and `createRequire(import.meta.url)` threw an error. It is now the address of the script, as it already was for workers, and the address of the file when Node loads a CommonJS or UMD output. This also holds for one file (`zntc file.js --format=cjs`, `transpile()`).
