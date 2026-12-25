---
"@zntc/core": patch
---

Lower private names in the computed keys of a class inside of a class, as in `class { static [this.#key] = 1 }`. The compiler stopped with "private reference … actual … expected …".
