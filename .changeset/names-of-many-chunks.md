---
"@zntc/core": patch
---

Build applications with many chunks faster. For each chunk, the bundler looked at all files of the application again to choose short names, and worked out again what each namespace import stands for. It does that once now. An application with 25,000 files in 81 chunks needs about 30% less time for bundling and minifying, one with 19,000 files in one chunk 7 to 15% less. Small projects take the same time.
