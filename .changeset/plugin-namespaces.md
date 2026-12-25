---
"@zntc/core": minor
"@zntc/web": patch
"@zntc/react-native": patch
---

Plugins can use `namespace` in `onResolve`, `onLoad` and `onTransform` as in esbuild. It was ignored before, so an `onLoad` for virtual modules received every file. A module is identified by its namespace and path, and `onLoad` may return `resolveDir` to say where its imports are looked up. An `onLoad` without a namespace also receives the modules of other namespaces; add `namespace: "file"` if it reads from the disk.
