---
"@zntc/core": patch
---

Keep the key of a short property in an assigned pattern when its variable gets another name, as in `if (o) { let x; ({ x } = o); await next(); use(x); }`. In an async or generator function, React Native builds read the property under the new name and got `undefined`.
