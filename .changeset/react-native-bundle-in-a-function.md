---
"@zntc/core": patch
"@zntc/wasm": patch
---

Wrap React Native bundles in a function unless `format` is set. Their top-level variables were global: an `import ErrorUtils` inside React Native replaced the global of the same name, and apps stopped before the first screen. Code that read a variable of the bundle as a global has to assign it to `globalThis`, and a library whose exports another tool reads needs `format: 'esm'`. Bundles of any size work: Hermes accepts at most 65,536 variables in a function, and the variables above that number are declared in a function around it.
