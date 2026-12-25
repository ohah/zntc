---
"@zntc/core": patch
---

Notice a new file that an import would find instead of the one it uses, while `watch()` or the dev server runs: `Button.ios.js` or `Button.ts` next to `Button.js`, a file next to a folder with an index, or a file at an earlier target of `paths`. Only a restart helped before. Deleting the file goes back to the old one.
