---
"@zntc/core": patch
---

Build classes for es2015 to es2021 whose constructor uses a name as `{ v }` that a field reads, too. The build stopped with `TransformError`, for example for `@apollo/client`. A property `.v` in a field no longer changes the name in the constructor.
