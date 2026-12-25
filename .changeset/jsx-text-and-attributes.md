---
"@zntc/core": minor
"@zntc/wasm": minor
---

Read JSX text and attributes as TypeScript and Babel do.

- Spaces next to a value no longer disappear: `{first} {last}` lost its space, and in text over several lines `Hello {name}, you` became `HelloAnn, you`.
- `title="a &amp; b"` is decoded, a backslash in an attribute is a backslash, and an attribute may contain line breaks, which used to end in a syntax error.
- An element may be the value of an attribute without braces: `icon=<Star />`.
