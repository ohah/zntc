---
"@zntc/core": patch
---

A name that a file re-exports from a CommonJS module, as in `export { a } from "./a.cjs"` or `export * from "./a.cjs"`, keeps its value in the files that import it. When another file of the bundle had a variable of the same name, the output could not be parsed ("Identifier 'a' has already been declared"), or both files read the same value. In a file that `require()` or `import()` loads, functions that read such a name stopped with "a is not defined".
