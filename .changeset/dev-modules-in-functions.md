---
"@zntc/core": patch
---

Start React Native apps faster in development. Every module of a development bundle has a function of its own now, because Hermes needs more time to compile a function the more variables it can see. The example app needs 0.38 s of CPU time to its first screen on React Native 0.85 instead of 0.64 s, and a large app 1.4 s instead of 4.8 s.
