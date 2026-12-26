---
'@zntc/core': patch
'@zntc/wasm': patch
---

Methods of an object that read `super` and stand in front of an `await` or `yield` of the same object work in ES5 output: `{ __proto__: base, m() { return super.m(); }, data: await load(), ...rest }`. They threw "Cannot convert undefined or null to object".
