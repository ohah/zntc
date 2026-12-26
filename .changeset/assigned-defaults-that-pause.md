---
"@zntc/core": patch
---

Keep the value before `?.` when a default of an assigned pattern pauses a generator or async function, as in `[a = list?.[await key()]] = []`. For ES5 and React Native the value was lost and the code threw a TypeError.
