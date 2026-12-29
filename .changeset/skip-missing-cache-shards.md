---
'@zntc/core': patch
---

Skip individual cache file lookups in missing directories after a pack miss. Workers publish new directories to each other and refresh the list on every build.
