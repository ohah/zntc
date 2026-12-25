---
"@zntc/core": patch
---

With an ES5 target, a class that reads a private name in the head of a `switch`, such as `switch (this.#kind)`, no longer stops the compiler. This is why cheerio could not be built for Node.
