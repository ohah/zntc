---
"@zntc/core": patch
---

Run minified development bundles. With `devMode` and `minify` together (`--dev --minify`), an app with a CommonJS package such as React stopped with "Cannot read properties of undefined (reading 'fn')", every update failed and loaded the page again, and a local variable could get the name of the file it reads from.
