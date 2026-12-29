---
'@zntc/core': patch
---

Speed up restoration of cached module symbols, scopes and references by checking fixed-size data in batches. Reject impossible record counts before allocating the corresponding arrays.
