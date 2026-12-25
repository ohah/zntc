---
"@zntc/core": patch
---

Watch mode no longer loses a file that is saved while a build runs. The watcher learns from the build which files to follow, and took a file saved in between for the one the build had read, so the output kept the old text until the next save. This concerned the first build most, in `watch()`, `--watch` and the native dev server.
