---
"@zntc/core": minor
---

Settings from every config that a `tsconfig.json` extends are applied, including lists, packages and configs that extend others themselves. Relative paths count from the config that contains them. A config that is missing, broken or extends itself is reported with its position. Projects that inherit settings such as `jsx`, `paths` or `target` may build differently, because those were partly ignored.
