---
"@zntc/core": minor
---

`--ascii-only` and `--quotes` (`asciiOnly`, `quotes`) now apply to bundles, including the code that the bundler adds. `asciiOnly` no longer changes the meaning of an escaped character, of a template that a tag reads, of names above U+FFFF, or of preserved JSX.
