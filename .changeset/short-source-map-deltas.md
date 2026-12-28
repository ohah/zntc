---
'@zntc/core': patch
---

Speed up source map generation by writing the four position fields together when each fits a single Base64 digit.
