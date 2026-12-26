---
"@zntc/core": patch
---

Build async methods whose `switch` reads a private member (`async #n() { switch (this.#t) {} }`) or whose objects and classes have a private member as key for the targets es2015 and es2016 again: the build stopped with "private reference", for example for `@prisma/client`.
