---
"@zntc/core": patch
---

Run the file that `import()` opens in a package with `"sideEffects": false` again, also when it exports nothing. With `splitting` and `preserveModules` its statements were missing. The same holds for a file whose whole namespace is read.
