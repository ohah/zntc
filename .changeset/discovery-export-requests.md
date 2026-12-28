---
'@zntc/core': patch
---

Reduce module discovery work by grouping import requests, keeping requested exports alongside module numbers and registering new paths in a single lookup.
