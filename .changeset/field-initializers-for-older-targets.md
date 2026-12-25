---
"@zntc/core": patch
---

Build classes for targets from es2015 to es2019 again when the value of a field uses `??`, `?.` or `??=`, as in `mode = this.config.mode ?? 'auto'`. The build stopped with "InvalidSymbol".
