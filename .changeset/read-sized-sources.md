---
'@zntc/core': patch
---

Read regular files directly into a buffer sized to the source. Reject files over the size limit before allocating the buffer, and keep the bounded stream reader for unknown sizes.
