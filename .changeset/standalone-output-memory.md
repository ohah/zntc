---
"@zntc/core": patch
---

Standalone transpilation reuses the set of nodes in the finished program while checking symbol identities and releases temporary tables before generating code. Bundling reserves room for strict mode directives when moving syntax trees out of parser memory.
