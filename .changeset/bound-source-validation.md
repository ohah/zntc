---
'@zntc/core': patch
---

Limit concurrent file permission checks on macOS and reuse open directories when validating cached source. Builds with an empty cache now check the file version on the open descriptor.
