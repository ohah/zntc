---
"@zntc/core": patch
"@zntc/wasm": patch
---

Run the main part of a CommonJS program that is bundled for Node. `if (require.main === module) start()` was never true in a bundle, so a command written like this did nothing. It is now true when Node starts the bundle, with `--format=cjs` and `--format=esm` (there it needs `import.meta.main`: Node 24.2, Bun or Deno), and false in the files that the program loads. With `--preserve-modules` it stays false.
