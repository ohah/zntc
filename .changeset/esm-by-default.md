---
"@zntc/core": minor
---

The native command line writes an ES module when no format is given, as the npm command line, `build()` and the WebAssembly version do. It wrapped bundles for the browser in a function (`iife`) before. Load the file with `<script type="module">`, or use `--format=iife` for a classic script. React Native bundles in one file are still wrapped. `globalName` and `globals` without a format give a warning, since they have no effect in an ES module.
