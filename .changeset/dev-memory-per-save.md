---
"@zntc/core": patch
---

`watch()`, `--watch` and `zntc dev` no longer grow with every save. Whenever the module graph was discovered again, every CommonJS package in it was prepared once more and the old copy was kept. Without development mode that was every save. In `zntc dev` it was every save of an app with CSS Modules, Sass or PostCSS, because those apps are built from a copy of their files, and every save of a file that nothing imports. A small React app grew by 20 to 30 MB each time. 0.1.10 did not have this.
