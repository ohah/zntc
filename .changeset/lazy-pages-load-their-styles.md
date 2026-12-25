---
"@zntc/core": patch
---

Load the style sheets of a lazy page when it is opened. The page of an app build linked the sheets of all pages, every used sheet was loaded a second time, and `import()` did not wait for it. Now the HTML links what the page needs at the start, and `import()` of a page ends when its sheets are there, too. A sheet that cannot be loaded does not stop the page.

- A shared sheet goes in front of the sheets that follow it in the order of the imports, so it can stand in front of the sheet of a page that was opened before.
- Rules of a lazy page no longer apply before the page is opened. An app that relied on them at the start has to import them there.
- The sheets are also found when `cssNames` puts them into another folder than `entryNames` puts the scripts.
