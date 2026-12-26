---
"@zntc/core": patch
"@zntc/wasm": patch
---

`transpile(code, { format: "cjs" })` and `zntc file.ts --format=cjs` keep what the file means. A default export next to named exports no longer drops the names, exported values that change are seen by the importer, imports run before the code, `export *` leaves the default and own names alone, `export * as ns` and `export { x as "a-b" }` work, and imported names are read at every use. A file with `import` or `export` is marked with `__esModule`, and a default import of a package with that mark is its default. `import x from "pkg"` of other packages is `module.exports`. TypeScript's `"esModuleInterop": false` in `tsconfig.json` turns that off.

A file whose only export is the default was `module.exports = value` before. It is `exports.default` now, as with esbuild, Babel and TypeScript, so `require("./file")` in hand-written CommonJS becomes `require("./file").default`. Bundles still write `module.exports = value`, and `outputExports` (`--output-exports=auto`) works for one file as it does for a bundle. It was ignored before.
