---
"@zntc/core": patch
---

`--minify` works again for files with JSX that stays JSX (`--jsx=preserve`, and the native program without `--jsx`). They stopped with "Generic prepass output failed exact semantic identity validation". In a single file, components no longer get lower-case names there: a lower-case tag is an HTML element.
