---
"@zntc/core": patch
---

React Native: `this`, `super` and `arguments` in the arrow functions of parameter defaults work, as in `constructor(options = () => super.options)` or `function log(count = () => arguments.length)`. The build stopped with an error, or `super()` in a default set the wrong `this`.
