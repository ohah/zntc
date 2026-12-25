---
"@zntc/core": minor
---

`with { type: "text" | "bytes" | "json" | "css" }` decides how an imported file is read, before its extension and `--loader`. Until now the attribute was ignored in a bundle, so `bytes` gave a string and `css` nothing at all. `css` gives a `CSSStyleSheet` that is not applied to the page. Plugins receive the attribute as `args.with` in `onLoad`.
