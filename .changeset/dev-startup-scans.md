---
'@zntc/web': patch
---

Reduce startup time and memory use in `zntc dev` for large projects. The server now checks each file once per scan while still catching changes made during startup.
