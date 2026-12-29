---
'@zntc/core': patch
---

Record statement positions while walking the transformed program so tree shaking can reuse them. Keep the separate validation pass for enum preludes and ambiguous or malformed trees.
