---
"@zntc/core": patch
"@zntc/web": patch
---

`zntc dev` no longer misses changes to files outside the app folder, like a stylesheet of the monorepo that the app imports. It relied on events of the system alone, which macOS drops when it is busy and does not send at all right after the server has started. The server now compares these files every second as well. A file that was saved while the server was reading it is read again.
