---
"@zntc/core": patch
---

Resolve packages whose `package.json` is larger than 1 MiB, such as icon packages that list every icon in `exports`, and import JSON files larger than 10 MiB. Both were treated as missing or unreadable.
