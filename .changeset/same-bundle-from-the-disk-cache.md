---
"@zntc/core": patch
---

A build that reads files from the disk cache gives the same bundle as the build before. With `verbatimModuleSyntax`, a file that is only imported with `import { type A } from './a'` ran in the first build and was missing in the next one.

In Flow files such an import no longer loads the other file, as with Babel and Metro. React Native bundles are a little smaller for it.
