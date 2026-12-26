---
"@zntc/core": patch
---

A mistake in a source file, like a name that is declared twice, is always reported with its place. Some builds, most of all in development, went on with such a file and ended with an internal error like `InvalidCrossChunkExport`.
