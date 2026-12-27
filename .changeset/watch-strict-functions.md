---
"@zntc/core": patch
---

In a live development build, an unchanged ES module keeps its prepared strict functions across edits. The watcher no longer copies its scopes and references into the same module's memory with each save.
