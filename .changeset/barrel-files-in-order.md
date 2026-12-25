---
"@zntc/core": patch
---

The files behind an index file that only passes on exports always run in the order of its statements. With many threads the order could change from build to build.
