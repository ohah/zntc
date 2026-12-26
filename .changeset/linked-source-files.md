---
"@zntc/core": patch
"@zntc/web": patch
---

A source file that is a symbolic link belongs to where it really is, as in Node: `src/link.js`, a link to `../real/real.js`, finds `./near.js` in `real`, not in `src`, and several links to one file are one module. With `preserveSymlinks` it stays where the link is.

An app with PostCSS, Sass or CSS Modules finds packages in the `node_modules` of a subfolder. The build used to stop with `ZNTC0100`.
