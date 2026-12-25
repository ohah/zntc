---
"@zntc/core": patch
---

With an ES5 target, private names such as `#h` or `#loop` no longer clash with variables that the compiler makes. The build failed with "Generic prepass output failed exact semantic identity validation", for example for lru-cache and for cheerio in Node.
