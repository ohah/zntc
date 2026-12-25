---
"@zntc/core": minor
"@zntc/wasm": minor
---

Stop with an explanation when `splitting` is used with `platform: "react-native"`. React Native loads one file, so the other files of such a build were never loaded. `import()` works without `splitting`: the module is in the bundle and runs when `import()` is called. `format: "iife"` can still be split, for apps that load further files with code of their own.
