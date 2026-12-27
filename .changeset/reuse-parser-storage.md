---
"@zntc/core": patch
---

Bundling reuses temporary parser memory across files in each worker batch. The scanner also skips redundant file metadata reads, AST visits for inactive plugins, and disk cache writes for modules whose license comments or Unicode line breaks require a fresh parse.
