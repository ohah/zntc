---
"@zntc/core": patch
---

Import a name of an external package through another file. `import { useState } from "./react.js"` with `export { useState } from "react"`, `export * from "react"` or `export * as React from "react"` in that file ended with `useState is not defined`. An entry that passes such names on exports them now in every format, and only its own.
