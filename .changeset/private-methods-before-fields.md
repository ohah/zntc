---
"@zntc/core": patch
---

Install the private methods and accessors of a class before its first field in output for targets up to es2021, wherever they stand in the class. `class A { x = this.#m(); #m() {} }` threw "attempted to get private field on non-instance", for example in `marked`.
