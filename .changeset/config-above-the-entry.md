---
"@zntc/core": patch
---

`zntc dev src/index.js --platform=react-native` reads the `zntc.config` and the `.env` files of the app. With an entry in a subfolder it looked only in that subfolder and ignored the config without a word. An app can also be started from a folder above it.
