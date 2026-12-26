---
"@zntc/core": patch
---

`import.meta.url` is the address of the page or script in every module of a development build for the browser. In modules that import something it was an empty string, so `new URL("/api", import.meta.url)` failed there. Saving a module that uses it, or a `new URL()` with an asset or a worker, updates the page instead of loading it again. The same holds when a module takes `import.meta` as an object: `const { url } = import.meta`.
