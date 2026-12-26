---
"@zntc/core": patch
---

Read a variable that its own file changes through a barrel in a React Native library (`--platform=react-native --preserve-modules`). `import { count } from "./index"` was undefined at its first use when `count` came from `export let count` of another file.
