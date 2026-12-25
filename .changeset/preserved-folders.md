---
"@zntc/core": minor
---

Keep the folders of the source with `--preserve-modules`. Without `--preserve-modules-root`, and for files outside of it, only the file name was used, so `button/index.js` and `input/index.js` stopped the build with `OutputPathCollision`. Names start at the root now, or at the folder that all files of the output share.

| Source | before | now | now with `--preserve-modules-root=src` |
| --- | --- | --- | --- |
| `src/index.js` | `dist/index.js` | `dist/index.js` | `dist/index.js` |
| `src/lib/x.js` | `dist/x.js` | `dist/lib/x.js` | `dist/lib/x.js` |

If a dependency is part of the output, the shared folder is the one above `src` and `node_modules`, and the entry becomes `dist/src/index.js`. Pass `--preserve-modules-root=src` (`preserveModulesRoot`) to keep it at `dist/index.js`. If you pointed to flat names such as `dist/x.js`, for example in `exports` of `package.json`, change them to `dist/lib/x.js`. Builds with all files in one folder, or all files below the given root, stay the same.

A relative `preserveModulesRoot` in the API and in config files now counts from the working directory. It had no effect.
