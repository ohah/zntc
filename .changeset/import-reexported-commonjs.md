---
"@zntc/core": patch
---

`import()` in a single file bundle keeps all members of a CommonJS module that the bundle also imports by name, and the members that a barrel re-exports from CommonJS modules. Tree shaking removed their assignments, so they were `undefined` or an empty object. `import()` of a package like `react-is` or `prop-types`, whose `package.json` says `"sideEffects": false`, was empty for the same reason.