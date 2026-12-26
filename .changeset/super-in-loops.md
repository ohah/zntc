---
'@zntc/core': patch
'@zntc/wasm': patch
---

`super` in methods of objects that are made in a loop with `await` or `yield` in the object reads the prototype of its own object in ES2015 to ES2018 output. All of them read the prototype of the last one: `for (const v of [0, 1]) list.push({ ...(await load()), __proto__: { v }, get g() { return super.v; } })` gave 1, 1.
