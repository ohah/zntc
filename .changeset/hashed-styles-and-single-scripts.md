---
"@zntc/core": minor
---

`zntc build` puts a hash into the names of all scripts and style sheets of the page: `main.css` is now `main-1a2b3c4d.css`, and with `--no-splitting` `bundle.js` is now `main-1a2b3c4d.js`. A server or template that names these files itself has to read the names from `index.html`.

A style sheet that a script imports is no longer missing from the page when the page links another sheet of the same name.
