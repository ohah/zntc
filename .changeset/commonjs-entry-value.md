---
"@zntc/core": minor
---

Export the value of a CommonJS entry. ES module output of such an entry (`--format=esm`, in one file and with `--splitting`) has `export default` with its `module.exports` now, and split CommonJS output sets `module.exports`. Both had no exports.
