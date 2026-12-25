---
"@zntc/core": patch
"@zntc/web": patch
---

`zntc dev` no longer reloads the page for files that did not change. On macOS, files written shortly before the server started could be reported late and cost the state of the page. Editors that save through a temporary or backup file, like JetBrains IDEs and Vim, reloaded the page with every save. Now a saved stylesheet or script is updated in place there, too. A save during the first build, or one that macOS does not report, no longer gets lost.
