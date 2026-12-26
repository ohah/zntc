---
"@zntc/core": patch
"@zntc/wasm": patch
---

Write smaller classes for ES5 and React Native. The methods and accessors of a class are properties of one object, `__classMethods(C.prototype, { a: function () {}, get b() {} })`, instead of a call of `Object.defineProperty` for each. They also stand in the order of the source now: of `get a() {}` and `a() {}` in one class the later one counts, and `Reflect.ownKeys(C.prototype)` gives the same order as in Node.
