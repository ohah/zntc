---
"@zntc/core": patch
---

With `--platform=node`, `events/`, `buffer/index.js` and other paths of npm packages that are named like a module of Node are bundled. They were left in the output as imports, which failed where the packages are not installed. For a browser, such a path is an error when the package is not installed, and no longer an empty module. `events`, `node:events`, `fs/promises` and the other modules of Node are treated as before.
