---
"@zntc/core": patch
"@zntc/web": patch
---

The development servers find `react-refresh` wherever an import of it would: in all folders above the app, as in a workspace with packages at its root, and for an app that is reached through a link. They only looked next to the entry file and in the working directory. They warned "react-refresh not found" although it was installed, and components of a linked app, or of an app served with `zntc --serve`, lost their state on a save.
