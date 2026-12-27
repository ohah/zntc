---
"@zntc/core": patch
---

The first request for a lazy route now waits for the file watcher to finish writing the chunk and its CSS. Concurrent visits share that build. A stale chunk on disk cannot satisfy the request before the new build finishes.
