---
"@zntc/core": patch
---

Report output files with the same name as the build error ZNTC0207. It names the output, the source files and a way out, such as the folder to pass with `--preserve-modules-root`. The build ended with `error: OutputPathCollision`, and `build()` without an output folder returned two files with one name.
