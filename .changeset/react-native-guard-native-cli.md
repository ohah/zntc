---
"@zntc/core": patch
---

The native command line sends an error that a React Native entry throws to `ErrorUtils.reportFatalError`, as the npm command line and Metro do. It ended the bundle without the error screen of the app before. `"entryErrorGuard": false` in `zntc.config.json` turns it off. With `--splitting`, chunks no longer call a guard function that they do not have ("__zntc_guarded is not defined"), and an entry in `iife` format has the guard, too.
