---
'@zntc/core': patch
---

Speed up tree shaking by tracking the first requested export of each module directly and sharing work when several re-export paths reach the same declaration.
