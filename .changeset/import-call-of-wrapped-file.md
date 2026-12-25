---
"@zntc/core": patch
---

Run a file that is opened with `import()` and also read with `require()`. With `--splitting`, and with `--preserve-modules` as ES modules, its code never ran and its exports were `undefined` (`m.default is not a function`). The same happened to every `import()` of a split React Native build and to exposed files of a federated build.
