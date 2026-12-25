---
"@zntc/core": minor
---

Implement all modes of `legalComments` / `--legal-comments` for JS and CSS bundles. License comments no longer vanish from bundles that are not minified: by default (`eof`) each is kept once at the end of its output file. `inline` leaves them in place, `linked` and `external` write `<output>.LEGAL.txt`. Comments starting with `//!` count as license comments too.
