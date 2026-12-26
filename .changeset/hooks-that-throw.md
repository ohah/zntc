---
"@zntc/core": minor
---

A plugin hook that throws now always fails the build. An error in `renderChunk`, `generateBundle`, `onAstFunction`, `onResolveContext` or a `manualChunks` function was dropped before, and the output was written without the work of the plugin. An error in `buildStart` names the plugin and its message instead of `PluginFailed` and is returned in `errors`, `buildEnd` and `closeBundle` are reported by `watch()`, too, and errors of plugins have a `stack`.
